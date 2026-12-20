defmodule BotArmyLlm.ProviderReachTest do
  @moduledoc """
  A proxy that cannot serve a chat request must not answer it.

  Measured 2026-12-16 against llm_proxy 0.18.8 on air and mini: `llm.request.chat` has one
  subscriber per node and **no queue group**, so both proxies receive every request and the
  fastest reply wins. Mini's pillar renders `OLLAMA_URL = http://127.0.0.1:11434` with an empty
  `OLLAMA_MINI_URL`, so its own node was never healthy and it probed its own loopback as if it
  were air. It answered every request `{:degraded_provider, ":no_providers_available"}` in
  ~40 ms — ahead of air's working proxy — and the fleet's LLM traffic failed for hours over a
  machine that was up and answering.

  The rule these tests pin: a node that cannot serve says nothing. The check that decides has
  to be one-sided — a wrong `false` silences a working proxy, a wrong `true` only means
  "answer as before" — so anything it cannot judge counts as reachable.
  """

  use ExUnit.Case, async: false
  @moduletag :core

  alias BotArmyLlm.LlmClient
  alias BotArmyLlm.NATS.Consumer

  defmodule Down do
    @moduledoc false
    def best_ollama_node(_complexity), do: {:error, :no_healthy_ollama_node}
    def best_ollama_node(_complexity, _node), do: {:error, {:node_unhealthy, "mini"}}
    def load_acceptable?, do: false
    def node_status, do: []
  end

  defmodule Up do
    @moduledoc false
    def best_ollama_node(_complexity), do: {:ok, {"http://127.0.0.1:11434", "gemma4:31b"}}

    def best_ollama_node(_complexity, _node),
      do: {:ok, {"http://127.0.0.1:11434", "gemma4:31b"}}

    def load_acceptable?, do: true
    def node_status, do: []
  end

  # Mini's shape on 2026-12-20: its own loopback answers (so the *implicit* question is yes),
  # while the node its allowlist names has no URL — `OLLAMA_MINI_URL` is blank on mini by
  # design. The implicit answer was the one the gate asked, and it was answering for a turn
  # that would never ask it.
  defmodule LoopbackOnly do
    @moduledoc false
    def best_ollama_node(_complexity), do: {:ok, {"http://127.0.0.1:11434", "ornith-1.5:9b"}}
    def best_ollama_node(_complexity, "mini"), do: {:error, {:node_not_configured, "mini"}}

    def best_ollama_node(_complexity, "air"),
      do: {:ok, {"http://127.0.0.1:11434", "ornith-1.5:9b"}}

    def load_acceptable?, do: true
    def node_status, do: []
  end

  defmodule Wedged do
    @moduledoc false
    def best_ollama_node(_complexity), do: {:error, :health_checker_busy}
    def best_ollama_node(_complexity, _node), do: {:error, :health_checker_not_running}
    def load_acceptable?, do: false
    def node_status, do: []
  end

  setup do
    saved_chain = Application.fetch_env(:bot_army_llm, :provider_chain)
    saved_checker = Application.fetch_env(:bot_army_llm, :ollama_health_checker)

    on_exit(fn ->
      restore(:provider_chain, saved_chain)
      restore(:ollama_health_checker, saved_checker)
    end)

    :ok
  end

  defp restore(key, :error), do: Application.delete_env(:bot_army_llm, key)
  defp restore(key, {:ok, value}), do: Application.put_env(:bot_army_llm, key, value)

  # `LOCAL_OLLAMA_MODELS` is the pillar's list, read through ConfigLoader; nil means unset.
  defp allowlist(nil), do: allowlist("")

  defp allowlist(json) when is_binary(json) do
    previous = Application.get_env(:bot_army_library_runtime, :config_data, %{})

    Application.put_env(
      :bot_army_library_runtime,
      :config_data,
      Map.put(previous, "LOCAL_OLLAMA_MODELS", json)
    )

    on_exit(fn ->
      Application.put_env(:bot_army_library_runtime, :config_data, previous)
    end)
  end

  defp given(chain, checker) do
    Application.put_env(:bot_army_llm, :provider_chain, chain)
    Application.put_env(:bot_army_llm, :ollama_health_checker, checker)
  end

  describe "LlmClient.reachable?/2" do
    test "a local-only chain with no healthy node cannot serve" do
      given([:ollama], Down)
      refute LlmClient.reachable?("hello", [])
    end

    test "a local-only chain with a healthy node can serve" do
      given([:ollama], Up)
      assert LlmClient.reachable?("hello", [])
    end

    test "a node the request pins by name is the node that has to answer" do
      given([:ollama], Down)
      refute LlmClient.reachable?("hello", ollama_node: "mini")
    end

    test "a cloud provider with a closed breaker can serve even when local is down" do
      given([:ollama, :openrouter], Down)

      # Another test in this VM may have tripped the breaker on its way past; a closed one is
      # the state this test is about.
      Enum.each(
        [:openrouter, :blackbox, :anthropic, :ollama, :ollama_cloud],
        &BotArmyLlm.CircuitBreaker.reset/1
      )

      assert LlmClient.reachable?("hello", []),
             "silencing a proxy that could have answered through the cloud would be worse " <>
               "than the bug it replaces"
    end

    test "a health checker that cannot answer is not a checker that said no" do
      # Both wedged shapes (busy, not running) and a checker module that does not exist. The
      # question was not answered; the honest verdict is "unknown", and unknown must not
      # silence a proxy.
      for checker <- [Wedged, BotArmyLlm.NoSuchHealthChecker] do
        given([:ollama], checker)

        assert LlmClient.reachable?("hello", []),
               "#{inspect(checker)} cannot judge, so it must not silence"
      end
    end

    test "a pinned provider that the chain does not allow is not reachable" do
      given([:ollama], Up)
      refute LlmClient.reachable?("hello", providers: [:anthropic])
    end

    test "the node a model is pinned to is the node asked about, not any healthy one" do
      given([:local_ollama], LoopbackOnly)
      allowlist(~s'[{"model": "qwen4:35b-a3b-q4_K_M", "node": "mini"}]')

      refute LlmClient.reachable?("hello",
               providers: [:local_ollama],
               model: "qwen4:35b-a3b-q4_K_M"
             ),
             "the implicit question is answered by mini's own loopback; the turn asks for the " <>
               "model's node, which this proxy cannot reach — answering it is how spots got " <>
               ":no_providers_available while air was serving the same request"
    end

    test "a model offered on several nodes is served wherever one of them answers" do
      given([:local_ollama], LoopbackOnly)
      allowlist(~s'[{"model": "small:2b", "nodes": ["mini", "air"]}]')

      assert LlmClient.reachable?("hello", providers: [:local_ollama], model: "small:2b")
    end

    test "a model the allowlist does not know is still answered here" do
      given([:local_ollama], LoopbackOnly)
      allowlist(~s'[{"model": "qwen4:35b-a3b-q4_K_M", "node": "mini"}]')

      assert LlmClient.reachable?("hello", providers: [:local_ollama], model: "not-configured"),
             "every proxy has the same allowlist, so the refusal is a fact of the request, " <>
               "not of this machine — the caller learns the allowed names in 40 ms"
    end

    test "an empty allowlist is answered here, so the caller is told it is empty" do
      given([:local_ollama], LoopbackOnly)
      allowlist(nil)

      assert LlmClient.reachable?("hello", providers: [:local_ollama], model: "anything")
    end
  end

  describe "the prompt door's gate (llm.prompt.submit)" do
    defmodule Answers do
      @moduledoc false
      def complete(text, _opts),
        do:
          {:ok,
           %{
             completion: "re: " <> text,
             model_used: "m",
             provider: :local_ollama,
             tokens_input: 1,
             tokens_output: 1
           }}
    end

    defmodule Exploding do
      @moduledoc false
      def complete(_text, _opts),
        do: raise("a prompt this proxy cannot serve was asked of the model")
    end

    test "a prompt pinned to a node this proxy cannot reach is not answered" do
      given([:local_ollama], LoopbackOnly)
      allowlist(~s([{"model": "qwen4:35b-a3b-q4_K_M", "node": "mini"}]))
      me = self()

      assert Consumer.run_prompt_door(
               %{
                 "text" => "dream",
                 "model" => "qwen4:35b-a3b-q4_K_M",
                 "source" => "local_ollama"
               },
               false,
               Exploding,
               &send(me, {:published, &1}),
               triage?: false
             ) == :deferred

      refute_receive {:published, _}, 50
    end

    test "the same prompt is answered where the node it names can serve it" do
      given([:local_ollama], Up)
      allowlist(~s([{"model": "qwen4:35b-a3b-q4_K_M", "node": "mini"}]))
      me = self()

      Consumer.run_prompt_door(
        %{"text" => "dream", "model" => "qwen4:35b-a3b-q4_K_M", "source" => "local_ollama"},
        false,
        Answers,
        &send(me, {:published, &1}),
        triage?: false
      )

      assert_receive {:published, %{"completion" => "re: dream"}}, 2_000
    end
  end

  describe "Consumer.serve_here?/2" do
    test "a proxy with nothing to serve stays silent on the chat subjects" do
      given([:ollama], Down)

      for subject <- [
            "llm.request.chat",
            "pi-go.llm.request.chat",
            "pi-go.llm.request.chat.urgent"
          ] do
        refute Consumer.serve_here?(%{"prompt" => "hello"}, subject),
               "#{subject}: answering from a node with no provider is what broke 2026-12-16"
      end
    end

    test "a proxy that can serve answers as it always did" do
      given([:ollama], Up)
      assert Consumer.serve_here?(%{"prompt" => "hello"}, "llm.request.chat")
    end

    test "the escape hatch restores the always-answer behaviour for a single-node fleet" do
      given([:ollama], Down)
      previous = System.get_env("LLM_STAY_SILENT_WITHOUT_PROVIDER")
      System.put_env("LLM_STAY_SILENT_WITHOUT_PROVIDER", "false")

      on_exit(fn ->
        if previous,
          do: System.put_env("LLM_STAY_SILENT_WITHOUT_PROVIDER", previous),
          else: System.delete_env("LLM_STAY_SILENT_WITHOUT_PROVIDER")
      end)

      assert Consumer.serve_here?(%{"prompt" => "hello"}, "llm.request.chat")
    end
  end
end
