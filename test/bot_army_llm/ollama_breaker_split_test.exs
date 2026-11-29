defmodule BotArmyLlm.OllamaBreakerSplitTest do
  use ExUnit.Case, async: false
  @moduletag :core

  # ollama.com's 429s on `*:cloud` models must not open the breaker local-only work shares.
  alias BotArmyLlm.{CircuitBreaker, LlmClient}

  defmodule Checker do
    def load_acceptable?, do: true
    def node_status, do: []
    def configured_model(_complexity), do: "ministral-3:8b"

    def best_ollama_node(_complexity) do
      send(Process.get(:test_pid), :reached_health_checker)
      {:error, :no_healthy_nodes}
    end

    def best_ollama_node(complexity, _node), do: best_ollama_node(complexity)
  end

  setup do
    for key <- [:ollama, :ollama_cloud], do: reset(key)

    previous = Application.get_env(:bot_army_llm, :ollama_health_checker)
    Application.put_env(:bot_army_llm, :ollama_health_checker, Checker)
    Process.put(:test_pid, self())

    keys = ~w(BLACKBOX_API_KEY OPENROUTER_API_KEY ANTHROPIC_API_KEY)
    saved = Enum.map(keys, &{&1, System.get_env(&1)})
    Enum.each(keys, &System.delete_env/1)

    on_exit(fn ->
      for key <- [:ollama, :ollama_cloud], do: reset(key)
      Application.delete_env(:bot_army_llm, :ollama_health_checker)
      if previous, do: Application.put_env(:bot_army_llm, :ollama_health_checker, previous)
      Enum.each(saved, fn {k, v} -> if v, do: System.put_env(k, v) end)
    end)

    :ok
  end

  describe "breaker_key/3" do
    test "a cloud model name, either suffix, uses the cloud breaker" do
      for model <- ["kimi-k3:cloud", "deepseek-v4.1-flash:cloud", "gemma4:31b-cloud"] do
        assert LlmClient.breaker_key(:ollama, :medium, model: model) == :ollama_cloud
      end
    end

    test "a local model name uses the local breaker" do
      assert LlmClient.breaker_key(:ollama, :medium, model: "ministral-3:8b") == :ollama

      assert LlmClient.breaker_key(:ollama, :light, model: "sorc/qwen3.5-uncensored:2b") ==
               :ollama
    end

    test "local-only requests use the local breaker even if a cloud-looking model is named" do
      assert LlmClient.breaker_key(:ollama, :uncensored, model: "x:cloud") == :ollama

      assert LlmClient.breaker_key(:ollama, :medium, model: "x:cloud", uncensored_tier: "light") ==
               :ollama
    end

    test "no model of its own falls to the configured default for the complexity" do
      System.put_env("OLLAMA_MODEL_LIGHT", "gemma4:31b-cloud")
      on_exit(fn -> System.delete_env("OLLAMA_MODEL_LIGHT") end)
      assert LlmClient.breaker_key(:ollama, :light, []) == :ollama_cloud
      assert LlmClient.breaker_key(:ollama, :light, model: "auto") == :ollama_cloud
      assert LlmClient.breaker_key(:ollama, :medium, []) == :ollama
    end

    test "other providers keep their own key" do
      assert LlmClient.breaker_key(:openrouter, :medium, model: "x:cloud") == :openrouter
      assert LlmClient.breaker_key(:local_ollama, :medium, []) == :local_ollama
    end
  end

  describe "the two breakers are independent" do
    test "tripping the cloud breaker leaves the local one allowing" do
      for _ <- 1..5, do: CircuitBreaker.record_failure(:ollama_cloud, {:http_error, 429})
      assert {:open, _} = CircuitBreaker.allow?(:ollama_cloud)
      assert CircuitBreaker.allow?(:ollama) == :ok
    end
  end

  describe "the provider chain" do
    @messages [%{"role" => "user", "content" => "hello there"}]

    test "an open cloud breaker refuses a cloud model without touching a node" do
      for _ <- 1..5, do: CircuitBreaker.record_failure(:ollama_cloud, {:http_error, 429})

      assert {:error, _} = LlmClient.complete_messages(@messages, model: "kimi-k3:cloud")
      refute_received :reached_health_checker
    end

    test "the same open cloud breaker does not refuse a local model" do
      for _ <- 1..5, do: CircuitBreaker.record_failure(:ollama_cloud, {:http_error, 429})

      assert {:error, _} = LlmClient.complete_messages(@messages, model: "ministral-3:8b")
      assert_received :reached_health_checker
    end

    test "local failures are counted on the local breaker, not the cloud one" do
      for _ <- 1..5,
          do: LlmClient.complete_messages(@messages, model: "ministral-3:8b")

      assert {:open, _} = CircuitBreaker.allow?(:ollama)
      assert CircuitBreaker.allow?(:ollama_cloud) == :ok
    end
  end

  defp reset(key) do
    case Registry.lookup(BotArmyLlm.CircuitBreakerRegistry, key) do
      [{pid, _}] ->
        :sys.replace_state(pid, fn state ->
          state
          |> Map.put(:circuit_state, :closed)
          |> Map.put(:failures, 0)
          |> Map.put(:opened_at, nil)
          |> Map.put(:cooldown_until, nil)
        end)

      _ ->
        :ok
    end
  end
end
