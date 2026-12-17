defmodule BotArmyLlm.ContributionTest do
  use ExUnit.Case, async: false
  @moduletag :core

  alias BotArmyLlm.Contribution
  alias BotArmyLlm.LlmClient

  defmodule EmbedPlug do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, _opts) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(
        200,
        Jason.encode!(%{"data" => [%{"embedding" => [0.5]}], "usage" => %{"prompt_tokens" => 7}})
      )
    end
  end

  defp sink_to(pid) do
    fn pending ->
      send(pid, {:flushed, pending})
      :ok
    end
  end

  defp start_counter(opts) do
    name = Keyword.get(opts, :name, :"contribution_#{System.unique_integer([:positive])}")
    start_supervised!({Contribution, Keyword.merge([name: name, flush_ms: 3_600_000], opts)})
    name
  end

  test "counts are grouped per day, host and kind, and summed" do
    server = start_counter(sink: sink_to(self()))

    Contribution.record("http://100.105.21.32:8092", "embed", 1, 30, 70, server)
    Contribution.record("http://100.105.21.32:8092", "embed", 1, 35, 90, server)
    Contribution.record("http://100.73.149.104:8093", "rerank", 20, nil, 900, server)
    :ok = Contribution.flush(server)

    assert_receive {:flushed, pending}
    today = Date.utc_today()

    assert pending[{today, "100.105.21.32:8092", "embed"}] ==
             %{requests: 2, items: 2, tokens: 65, busy_ms: 160}

    assert pending[{today, "100.73.149.104:8093", "rerank"}] ==
             %{requests: 1, items: 20, tokens: 0, busy_ms: 900}
  end

  test "a failed flush keeps the counts for the next one" do
    test_pid = self()
    {:ok, attempts} = Agent.start_link(fn -> 0 end)

    sink = fn pending ->
      if Agent.get_and_update(attempts, &{&1, &1 + 1}) == 0 do
        {:error, :db_down}
      else
        send(test_pid, {:flushed, pending})
        :ok
      end
    end

    server = start_counter(sink: sink)
    Contribution.record("http://127.0.0.1:11434", "embed", 1, 5, 10, server)
    :ok = Contribution.flush(server)
    refute_received {:flushed, _}

    :ok = Contribution.flush(server)
    assert_receive {:flushed, pending}
    assert [%{requests: 1}] = Map.values(pending)
  end

  test "an empty flush does not call the sink" do
    server = start_counter(sink: sink_to(self()))
    :ok = Contribution.flush(server)
    refute_received {:flushed, _}
  end

  test "host is host:port, with the scheme's default port filled in" do
    assert Contribution.host("http://100.105.21.32:8092") == "100.105.21.32:8092"
    assert Contribution.host("https://openrouter.ai/api/v1/embeddings") == "openrouter.ai:443"
  end

  test "a local host is named after this machine" do
    {:ok, hostname} = :inet.gethostname()
    assert Contribution.name("127.0.0.1:11434") == to_string(hostname)
  end

  test "a handheld embedding is counted against the host that served it" do
    if Process.whereis(Contribution),
      do: flunk("Contribution already running; run without BOT_ARMY_LLM_TEST_REPO")

    start_counter(name: Contribution, sink: sink_to(self()))

    {:ok, s} = :gen_tcp.listen(0, [:binary, active: false])
    {:ok, {_, port}} = :inet.sockname(s)
    :ok = :gen_tcp.close(s)
    {:ok, pid} = Bandit.start_link(plug: EmbedPlug, port: port, startup_log: false)
    Process.unlink(pid)
    on_exit(fn -> if Process.alive?(pid), do: Supervisor.stop(pid) end)

    keys = ~w(BOT_ARMY_LLM_EMBED_PROVIDER_CHAIN BOT_ARMY_LLM_HANDHELD_EMBED_URL)
    previous = Map.new(keys, &{&1, System.get_env(&1)})

    on_exit(fn ->
      Enum.each(previous, fn
        {k, nil} -> System.delete_env(k)
        {k, v} -> System.put_env(k, v)
      end)
    end)

    System.put_env("BOT_ARMY_LLM_EMBED_PROVIDER_CHAIN", "handheld")
    System.put_env("BOT_ARMY_LLM_HANDHELD_EMBED_URL", "http://127.0.0.1:#{port}")

    assert {:ok, _} = LlmClient.embed("count me", "nomic-embed-text")
    :ok = Contribution.flush()

    assert_receive {:flushed, pending}

    assert %{requests: 1, items: 1, tokens: 7} =
             pending[{Date.utc_today(), "127.0.0.1:#{port}", "embed"}]
  end
end
