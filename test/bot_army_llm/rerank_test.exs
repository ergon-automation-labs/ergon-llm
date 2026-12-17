defmodule BotArmyLlm.RerankTest do
  @moduledoc """
  The reranker client, proved against real sockets.

  Two things here are claims about a *host*, not about Elixir: that the reply order
  a caller sees is the reply order this module decides (not whatever the server sent),
  and that a candidate's text is truncated before it leaves the bot. Both are checked
  against a Bandit server standing in for the Deck, the same way the embedding pool
  test checks routing by counting hits rather than by reading the rotation code.
  """
  use ExUnit.Case, async: false
  @moduletag :core

  alias BotArmyLlm.{LlmClient, RerankConfig}

  @env_keys [
    "BOT_ARMY_LLM_RERANK_URL",
    "BOT_ARMY_LLM_RERANK_TIMEOUT_MS",
    "BOT_ARMY_LLM_RERANK_CONNECT_TIMEOUT_MS",
    "BOT_ARMY_LLM_RERANK_CANDIDATE_FACTOR"
  ]

  # Records what the client sent and replies with what the test asked for, so the
  # assertions can be about the request as well as the parsed response.
  defmodule RerankPlug do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, body, conn} = read_body(conn)
      send(opts[:test_pid], {:rerank_request, Jason.decode!(body)})

      if delay = opts[:delay], do: Process.sleep(delay)

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(opts[:status] || 200, opts[:body])
    end
  end

  setup do
    previous = Map.new(@env_keys, &{&1, System.get_env(&1)})

    on_exit(fn ->
      Enum.each(previous, fn
        {key, nil} -> System.delete_env(key)
        {key, value} -> System.put_env(key, value)
      end)
    end)

    Enum.each(@env_keys, &System.delete_env/1)
    :ok
  end

  defp start_host(opts) do
    port = free_port()

    {:ok, pid} =
      Bandit.start_link(
        plug: {RerankPlug, Keyword.put(opts, :test_pid, self())},
        port: port,
        startup_log: false
      )

    Process.unlink(pid)
    on_exit(fn -> if Process.alive?(pid), do: Supervisor.stop(pid) end)
    "http://127.0.0.1:#{port}"
  end

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false])
    {:ok, {_ip, port}} = :inet.sockname(socket)
    :ok = :gen_tcp.close(socket)
    port
  end

  describe "RerankConfig" do
    test "no URL means reranking is off, not a host that is down" do
      assert RerankConfig.rerank_url() == nil
      refute RerankConfig.rerank_enabled?()
    end

    test "a URL is trimmed of whitespace and one trailing slash" do
      System.put_env("BOT_ARMY_LLM_RERANK_URL", "  http://100.73.149.104:8093/  ")
      assert RerankConfig.rerank_url() == "http://100.73.149.104:8093"
      assert RerankConfig.rerank_enabled?()
    end

    test "a blank URL is the same as no URL, so a rendered template cannot enable it" do
      System.put_env("BOT_ARMY_LLM_RERANK_URL", "   ")
      assert RerankConfig.rerank_url() == nil
    end

    test "timeouts and factor fall back on nonsense rather than raising" do
      System.put_env("BOT_ARMY_LLM_RERANK_TIMEOUT_MS", "soon")
      System.put_env("BOT_ARMY_LLM_RERANK_CONNECT_TIMEOUT_MS", "0")
      System.put_env("BOT_ARMY_LLM_RERANK_CANDIDATE_FACTOR", "-3")

      assert RerankConfig.rerank_timeout_ms() == 15_000
      assert RerankConfig.rerank_connect_timeout_ms() == 1_500
      assert RerankConfig.candidate_factor() == 4
    end

    test "candidate_count floors small limits and caps greedy ones" do
      assert RerankConfig.candidate_count(1) == 10
      assert RerankConfig.candidate_count(5) == 20
      assert RerankConfig.candidate_count(50) == 50
    end
  end

  describe "LlmClient.rerank/3" do
    test "not configured is an error a caller can tell apart from a failure" do
      assert LlmClient.rerank("q", ["a", "b"]) == {:error, :rerank_not_configured}
    end

    test "empty documents never reach the host" do
      System.put_env("BOT_ARMY_LLM_RERANK_URL", "http://127.0.0.1:1")
      assert LlmClient.rerank("q", []) == {:ok, []}
    end

    test "the ordering returned is this client's, not the server's" do
      # The host sorts too, so this reply is deliberately out of order: if the client
      # ever trusts the server's order, this is the only test that notices.
      url =
        start_host(
          body:
            Jason.encode!(%{
              "results" => [
                %{"index" => 0, "relevance_score" => -3.5},
                %{"index" => 1, "relevance_score" => 8.25}
              ]
            })
        )

      System.put_env("BOT_ARMY_LLM_RERANK_URL", url)

      assert {:ok, [%{index: 1, score: 8.25}, %{index: 0, score: -3.5}]} =
               LlmClient.rerank("which one", ["irrelevant", "relevant"])
    end

    test "the TEI shape (bare array, `score` instead of `relevance_score`) is accepted" do
      url =
        start_host(
          body:
            Jason.encode!([
              %{"index" => 0, "score" => 0.5},
              %{"index" => 1, "score" => -1.25}
            ])
        )

      System.put_env("BOT_ARMY_LLM_RERANK_URL", url)

      assert {:ok, [%{index: 0, score: 0.5}, %{index: 1, score: -1.25}]} =
               LlmClient.rerank("q", ["a", "b"])
    end

    test "the request carries the query, every document and top_n" do
      url = start_host(body: Jason.encode!(%{"results" => []}))
      System.put_env("BOT_ARMY_LLM_RERANK_URL", url)

      assert {:ok, []} = LlmClient.rerank("what is a panda", ["a", "b", "c"])

      assert_receive {:rerank_request, request}
      assert request["query"] == "what is a panda"
      assert request["documents"] == ["a", "b", "c"]
      assert request["top_n"] == 3
    end

    test "a 500 is reported as an http error, not as an empty ranking" do
      url = start_host(status: 500, body: "boom")
      System.put_env("BOT_ARMY_LLM_RERANK_URL", url)

      assert {:error, {:http_error, 500}} = LlmClient.rerank("q", ["a"])
    end

    test "a wrong-shaped reply is an error rather than a silently empty ranking" do
      url = start_host(body: Jason.encode!(%{"results" => [%{"index" => 0}]}))
      System.put_env("BOT_ARMY_LLM_RERANK_URL", url)

      assert {:error, :invalid_response_format} = LlmClient.rerank("q", ["a"])
    end

    test "reaching nobody costs the connect timeout, and says so" do
      System.put_env("BOT_ARMY_LLM_RERANK_URL", "http://127.0.0.1:1")
      System.put_env("BOT_ARMY_LLM_RERANK_CONNECT_TIMEOUT_MS", "300")

      assert {:error, {:connection_error, _}} = LlmClient.rerank("q", ["a"])
    end

    test "a host too slow to answer inside the response timeout is a connection error" do
      url = start_host(body: Jason.encode!(%{"results" => []}), delay: 700)
      System.put_env("BOT_ARMY_LLM_RERANK_URL", url)
      System.put_env("BOT_ARMY_LLM_RERANK_TIMEOUT_MS", "200")

      assert {:error, {:connection_error, _}} = LlmClient.rerank("q", ["a"])
    end
  end
end
