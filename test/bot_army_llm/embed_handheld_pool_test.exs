defmodule BotArmyLlm.EmbedHandheldPoolTest do
  @moduledoc """
  A pool of handheld embedding hosts, proved against real sockets.

  The failure this guards against is subtle: `handheld_url` used to hold one URL, and
  the fleet's Steam Deck sleeps while its Tailscale name keeps resolving. Adding a
  second host is only worth anything if (a) a request never dies because the *first*
  host is asleep, and (b) the spare host's capacity is actually used. Both are claims
  about routing, so both are checked by counting hits on two live endpoints rather
  than by reading the code that rotates them.
  """
  use ExUnit.Case, async: false
  @moduletag :core

  alias BotArmyLlm.EmbeddingConfig
  alias BotArmyLlm.LlmClient

  @env_keys [
    "BOT_ARMY_LLM_EMBED_PROVIDER_CHAIN",
    "BOT_ARMY_LLM_HANDHELD_EMBED_URL",
    "BOT_ARMY_LLM_HANDHELD_EMBED_TIMEOUT_MS",
    "BOT_ARMY_LLM_HANDHELD_CONNECT_TIMEOUT_MS",
    "BOT_ARMY_LLM_HANDHELD_ROUTING"
  ]

  defmodule CountingPlug do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, opts) do
      send(opts[:test_pid], {:hit, opts[:name]})

      if opts[:dead] do
        send_resp(conn, 503, "asleep")
      else
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(
          200,
          Jason.encode!(%{"data" => [%{"embedding" => [0.25, 0.5, 0.75]}]})
        )
      end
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
    System.put_env("BOT_ARMY_LLM_EMBED_PROVIDER_CHAIN", "handheld")
    :ok
  end

  defp start_host(name, opts \\ []) do
    port = free_port()

    {:ok, pid} =
      Bandit.start_link(
        plug: {CountingPlug, [name: name, test_pid: self(), dead: opts[:dead]]},
        port: port,
        startup_log: false
      )

    # The test process owns no supervision of Bandit; leaving the link in place makes
    # the server's shutdown race ExUnit's on_exit and fail the test after it passed.
    Process.unlink(pid)
    on_exit(fn -> if Process.alive?(pid), do: Supervisor.stop(pid) end)
    "http://127.0.0.1:#{port}"
  end

  # Bandit cannot be asked for its port before it binds, so reserve one, let it go,
  # and hand it over. The window is microseconds and this is a test, not a service.
  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false])
    {:ok, {_ip, port}} = :inet.sockname(socket)
    :ok = :gen_tcp.close(socket)
    port
  end

  defp drain_hits(name, acc \\ 0) do
    receive do
      {:hit, ^name} -> drain_hits(name, acc + 1)
    after
      0 -> acc
    end
  end

  test "rotation alternates between hosts and every request succeeds" do
    a = start_host(:a)
    b = start_host(:b)

    System.put_env("BOT_ARMY_LLM_HANDHELD_EMBED_URL", "#{a},#{b}")
    # Rotation is a turn order, so a fixed starting point makes the split an
    # assertion instead of a probability. Without this the old coin-flip
    # implementation passed most runs and failed a release build at 18:37.
    LlmClient.reset_handheld_rotation()

    for i <- 1..20 do
      assert {:ok, %{embedding: [0.25, 0.5, 0.75]}} =
               LlmClient.embed("rotation probe #{i}", "nomic-embed-text")
    end

    hits_a = drain_hits(:a)
    hits_b = drain_hits(:b)

    assert hits_a + hits_b == 20
    # Exactly half each: 20 sequential calls over two hosts is 10 turns apiece, and
    # an even split is what "assist with load" claims.
    assert hits_a == 10 and hits_b == 10
  end

  test "failover keeps the slow host idle while the first one answers" do
    a = start_host(:a)
    b = start_host(:b)

    System.put_env("BOT_ARMY_LLM_HANDHELD_EMBED_URL", "#{a},#{b}")
    System.put_env("BOT_ARMY_LLM_HANDHELD_ROUTING", "failover")

    for i <- 1..5 do
      assert {:ok, _} = LlmClient.embed("failover probe #{i}", "nomic-embed-text")
    end

    assert drain_hits(:a) == 5
    assert drain_hits(:b) == 0
  end

  test "a sleeping first host costs one connect timeout and the second host answers" do
    b = start_host(:b)

    # :1 is the refused-connection port: what a slept Steam Deck looks like to a
    # caller, except a Tailscale address hangs rather than refusing, which is why the
    # connect timeout is its own number.
    System.put_env("BOT_ARMY_LLM_HANDHELD_EMBED_URL", "http://127.0.0.1:1,#{b}")
    System.put_env("BOT_ARMY_LLM_HANDHELD_CONNECT_TIMEOUT_MS", "300")

    assert {:ok, %{embedding: [0.25, 0.5, 0.75]}} =
             LlmClient.embed("first host is asleep", "nomic-embed-text")

    assert drain_hits(:b) == 1
  end

  @tag :integration
  @tag timeout: 60_000
  test "a hung first host costs the connect timeout, not the embed timeout (real Nova behind it)" do
    # 10.255.255.1 is the shape of a Steam Deck that went to sleep: the address still
    # exists, the SYN goes nowhere, and nothing answers to refuse it. Measured
    # 2026-12-16 the fleet spent its whole 5000 ms handheld timeout on
    # `:connect_timeout`; with the pool, the second host must answer inside that.
    System.put_env(
      "BOT_ARMY_LLM_HANDHELD_EMBED_URL",
      "http://10.255.255.1:8092,http://100.105.21.32:8092"
    )

    System.put_env("BOT_ARMY_LLM_HANDHELD_CONNECT_TIMEOUT_MS", "1500")
    System.put_env("BOT_ARMY_LLM_HANDHELD_ROUTING", "failover")

    {micros, result} = :timer.tc(fn -> LlmClient.embed("hung first host", "nomic-embed-text") end)
    ms = div(micros, 1000)

    assert {:ok, %{embedding: embedding}} = result
    assert length(embedding) == 768
    assert ms < 5_000, "took #{ms} ms: the hang was not capped by the connect timeout"
    IO.puts("  hung first host, answered in #{ms} ms")
  end

  test "a dead host behind a live spare is benched by its own breaker, not retried every turn" do
    deck = start_host(:deck, dead: true)
    nova = start_host(:nova)

    System.put_env("BOT_ARMY_LLM_HANDHELD_EMBED_URL", "#{deck},#{nova}")
    LlmClient.reset_handheld_rotation()

    for i <- 1..40 do
      assert {:ok, _} = LlmClient.embed("dead deck #{i}", "nomic-embed-text")
    end

    # The pool's own breaker sees every request succeed, so before per-host breakers the
    # dead host was asked on every other turn (20 of 40) and its connect timeout paid each time.
    assert drain_hits(:deck) == 5
    assert drain_hits(:nova) == 40
    assert BotArmyLlm.CircuitBreaker.get_state("handheld_host:#{deck}").state == :open
    assert BotArmyLlm.CircuitBreaker.get_state(:handheld).state == :closed
  end

  test "the pool does not leak into the provider chain: a single URL still parses to one host" do
    System.put_env("BOT_ARMY_LLM_HANDHELD_EMBED_URL", "http://100.73.149.104:8091")
    assert EmbeddingConfig.handheld_embed_urls() == ["http://100.73.149.104:8091"]
  end
end
