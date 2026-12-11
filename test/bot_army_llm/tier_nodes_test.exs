defmodule BotArmyLlm.TierNodesTest do
  @moduledoc """
  A tier that names several nodes is a fallback chain: the first machine that will take the turn
  answers, and a machine the health view refuses is passed over instead of ending the request.

  Before this the light tier was pinned to one node, so that node's health was the tier's health:
  a 60-second probe that timed out behind a long generation took the whole tier out of service
  while its queue was advertising ten minutes of waiting, and every short answer came back as the
  deterministic fallback in zero milliseconds. The pillar could not say "either of these" at all —
  `uncensored_tiers` only knew a single `node`.
  """

  use ExUnit.Case, async: false
  @moduletag :core

  alias BotArmyLlm.LlmClient

  defmodule Health do
    @moduledoc false

    # mini refuses (a busy node that the probe could not reach), air is up and is the port the
    # test's HTTP server is listening on. Which node was asked is mailed to the test.
    def best_ollama_node(_complexity, node) do
      send(Application.fetch_env!(:bot_army_llm, :tier_test_pid), {:asked, node})

      case node do
        "mini" -> {:error, {:node_unhealthy, "mini"}}
        "air" -> {:ok, {Application.fetch_env!(:bot_army_llm, :tier_test_url), "default"}}
      end
    end

    def best_ollama_node(_complexity), do: {:error, :no_healthy_ollama_node}
    def node_status, do: []
  end

  # Minimal local HTTP server: one native /api/chat answer per connection, no test deps.
  defp start_server(body) do
    parent = self()

    pid =
      spawn(fn ->
        {:ok, lsock} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
        {:ok, port} = :inet.port(lsock)
        send(parent, {:port, port})
        accept(lsock, body)
      end)

    receive do
      {:port, port} -> {port, pid}
    after
      1_000 -> flunk("server did not start")
    end
  end

  defp accept(lsock, body) do
    case :gen_tcp.accept(lsock, 10_000) do
      {:ok, sock} ->
        :gen_tcp.recv(sock, 0, 1_000)

        response =
          "HTTP/1.1 200 OK\r\ncontent-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n" <>
            body

        :gen_tcp.send(sock, response)
        :gen_tcp.close(sock)
        accept(lsock, body)

      {:error, _reason} ->
        :ok
    end
  end

  setup do
    previous = Application.get_env(:bot_army_llm, :ollama_health_checker)
    Application.put_env(:bot_army_llm, :ollama_health_checker, Health)
    Application.put_env(:bot_army_llm, :tier_test_pid, self())

    on_exit(fn ->
      System.delete_env("OLLAMA_UNCENSORED_TIERS")
      Application.delete_env(:bot_army_llm, :tier_test_pid)
      Application.delete_env(:bot_army_llm, :tier_test_url)

      if previous,
        do: Application.put_env(:bot_army_llm, :ollama_health_checker, previous),
        else: Application.delete_env(:bot_army_llm, :ollama_health_checker)
    end)

    # The breaker is application state, not per-test state: a sibling test that deliberately
    # fails five ollama calls leaves it open, and these tests then read "circuit open" where
    # they meant to read the node chain (seen as 3 failures under a different seed).
    BotArmyLlm.CircuitBreaker.reset(:ollama)

    :ok
  end

  test "the first refusal does not end the request: the next node answers" do
    {port, _server} = start_server(~s({"message":{"content":"from air"}}))
    Application.put_env(:bot_army_llm, :tier_test_url, "http://127.0.0.1:#{port}")

    System.put_env(
      "OLLAMA_UNCENSORED_TIERS",
      Jason.encode!(%{"light" => %{"model" => "m-light", "nodes" => ["mini", "air"]}})
    )

    assert {:ok, %{completion: "from air", model_used: "m-light"}} =
             LlmClient.complete("hi", model_type: :uncensored, uncensored_tier: :light)

    assert_received {:asked, "mini"}
    assert_received {:asked, "air"}
  end

  test "every node refusing is a refusal, and the warning names the node" do
    System.put_env(
      "OLLAMA_UNCENSORED_TIERS",
      Jason.encode!(%{"light" => %{"model" => "m-light", "nodes" => ["mini"]}})
    )

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, :no_providers_available} =
                 LlmClient.complete("hi", model_type: :uncensored, uncensored_tier: :light)
      end)

    assert log =~ ~s({:node_unhealthy, "mini"})
    assert_received {:asked, "mini"}
  end

  # The chat path is the one every bot uses (`llm.request.chat`), and it had its own copy of the
  # node choice: it called `best_ollama_node_for/2` directly, so a tier's nodes list was honoured
  # on a single-turn `complete/2` and ignored on every conversation. This is the same fallback,
  # asked through the multi-turn door.
  test "the chat path walks the same chain as the single-turn path" do
    {port, _server} = start_server(~s({"message":{"content":"from air"}}))
    Application.put_env(:bot_army_llm, :tier_test_url, "http://127.0.0.1:#{port}")

    System.put_env(
      "OLLAMA_UNCENSORED_TIERS",
      Jason.encode!(%{"light" => %{"model" => "m-light", "nodes" => ["mini", "air"]}})
    )

    messages = [%{"role" => "user", "content" => "hi"}]

    assert {:ok, %{completion: "from air", model_used: "m-light"}} =
             LlmClient.complete_messages(messages,
               model_type: :uncensored,
               uncensored_tier: :light
             )

    assert_received {:asked, "mini"}
    assert_received {:asked, "air"}
  end
end
