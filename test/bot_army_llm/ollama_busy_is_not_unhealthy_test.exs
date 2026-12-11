defmodule BotArmyLlm.OllamaBusyIsNotUnhealthyTest do
  # async: false — the queue's name is a global env seam (see BotArmyLlm.NodeQueue).
  use ExUnit.Case, async: false
  @moduletag :core

  # The bug this pins, as observed on mini 2026-11-30: the health checker probes every
  # 60 s with a one-token generation. That generation queues behind the node's real
  # slots like any other request, so on a loaded machine it lost the race to its own
  # 15 s timeout and the node was marked unhealthy — 0 ms later every caller got
  # `no_providers_available` while each still held a ten-minute budget to wait
  # (`max_wait_ms`). A machine that was busy was reported as a machine that was gone.
  #
  # These tests are hermetic: the "wedged" node is a local socket that accepts and
  # never replies, and the queue is a real NodeQueue started under a test name.

  alias BotArmyLlm.{NodeQueue, OllamaHealthChecker}

  setup do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)
    test_pid = self()

    acceptor =
      spawn(fn ->
        case :gen_tcp.accept(listen, 30_000) do
          {:ok, _socket} ->
            send(test_pid, :probe_connected)
            Process.sleep(:infinity)

          _ ->
            :ok
        end
      end)

    on_exit(fn ->
      Process.exit(acceptor, :kill)
      :gen_tcp.close(listen)
      Application.delete_env(:bot_army_llm, :node_queue_server)
      OllamaHealthChecker.publish_url_owners(%{})
    end)

    %{port: port}
  end

  defp start_queue(opts \\ []) do
    name = :"node_queue_busy_#{System.unique_integer([:positive])}"
    Application.put_env(:bot_army_llm, :node_queue_server, name)
    {:ok, pid} = NodeQueue.start_link(Keyword.put(opts, :name, name))
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    name
  end

  # The queue keys a slot by the node's name, and learns the name from the
  # probe's URL -> node map. Publishing it here is what the prober does after a
  # real probe; without it the key is the bare URL and nothing lines up.
  defp wait_until(fun, attempts \\ 100) do
    cond do
      fun.() -> :ok
      attempts == 0 -> flunk("condition never became true")
      true -> Process.sleep(20) && wait_until(fun, attempts - 1)
    end
  end

  defp publish(url), do: OllamaHealthChecker.publish_url_owners(%{air: %{url: url, urls: [url]}})

  # A slot held by somebody who is not the test process, so the release cannot
  # depend on the test's own liveness.
  defp hold(url) do
    test = self()

    pid =
      spawn(fn ->
        :ok = NodeQueue.acquire(url)
        send(test, {:holding, self()})

        receive do
          :release -> NodeQueue.release(url)
        end
      end)

    assert_receive {:holding, ^pid}, 1_000
    on_exit(fn -> Process.exit(pid, :kill) end)
    pid
  end

  defp state(port, timeout_ms \\ 1_500) do
    %{
      nodes: %{
        air: %{
          url: "http://127.0.0.1:#{port}",
          latency_ms: nil,
          last_probe_at: nil,
          healthy: false,
          memory_pressure: nil,
          cpu_load: nil,
          busy: false,
          enabled: true,
          explicit_only: false,
          default_model: nil,
          probe_model: "gemma3:1b"
        }
      },
      probe_model: "gemma3:1b",
      probe_timeout_ms: timeout_ms,
      probe_in_flight: false,
      degraded_latency_ms: 8_000
    }
  end

  # Runs one probe cycle against the state and returns the state it settled on.
  defp probe(state) do
    {:noreply, probing} = OllamaHealthChecker.handle_info(:probe, state)
    assert probing.probe_in_flight
    assert_receive {:probe_result, settled}, 10_000
    settled
  end

  test "a probe that times out while a slot is held leaves the node healthy but busy",
       %{port: port} do
    start_queue()
    url = "http://127.0.0.1:#{port}"
    publish(url)
    hold(url)

    settled = probe(state(port))

    assert settled.nodes.air.healthy
    assert settled.nodes.air.busy
    assert settled.nodes.air.latency_ms == nil

    # The routing consequence: the node still answers a caller who names it, which
    # is what a tier's fallback chain and every "mini is the only 9b" request do.
    assert {:reply, {:ok, {url, "ministral-3:3b"}}, _} =
             OllamaHealthChecker.handle_call({:best_node, :light, "air"}, self(), settled)

    assert url == "http://127.0.0.1:#{port}"
  end

  test "a probe that queued behind work stays busy after the work finishes", %{port: port} do
    start_queue()
    url = "http://127.0.0.1:#{port}"
    publish(url)
    holder = hold(url)

    # The live case, 2026-11-30 11:55:02 on air: the probe is sent while both slots are
    # working, then the turns finish, then the probe times out into an empty queue.
    # Reading the queue only at failure time called that "unhealthy" and demoted a
    # machine that had been busy a second earlier.
    {:noreply, probing} = OllamaHealthChecker.handle_info(:probe, state(port, 2_500))
    assert probing.probe_in_flight

    # The probe runs in its own process and reads the queue just before it connects.
    # Releasing before that read lets the probe start into an empty queue — a different
    # case (the empty-queue test below), and the 1-in-5 flake this used to be.
    assert_receive :probe_connected, 5_000
    send(holder, :release)
    assert_receive {:probe_result, settled}, 10_000

    assert settled.nodes.air.healthy
    assert settled.nodes.air.busy
  end

  test "a probe that times out with an empty queue is unhealthy", %{port: port} do
    start_queue()

    settled = probe(state(port))

    refute settled.nodes.air.healthy
    refute settled.nodes.air.busy

    assert {:reply, {:error, {:node_unhealthy, "air"}}, _} =
             OllamaHealthChecker.handle_call({:best_node, :light, "air"}, self(), settled)
  end

  test "a refused connection stays unhealthy even with a slot held" do
    start_queue()

    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)
    :gen_tcp.close(listen)

    url = "http://127.0.0.1:#{port}"
    publish(url)
    hold(url)

    settled = probe(state(port))

    # A daemon that is not there is not a daemon that is busy. The slot it claims to
    # hold belongs to a caller who will time out and release it.
    refute settled.nodes.air.healthy
    refute settled.nodes.air.busy
  end

  # An ollama that answers, but takes its time: the degraded-latency path, where the
  # same bug lived at 8 s instead of 15 s.
  defp slow_listener(delay_ms) do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)

    acceptor =
      spawn(fn ->
        case :gen_tcp.accept(listen, 30_000) do
          {:ok, socket} ->
            Process.sleep(delay_ms)

            :gen_tcp.send(
              socket,
              "HTTP/1.1 200 OK\r\ncontent-length: 2\r\nconnection: close\r\n\r\n{}"
            )

            Process.sleep(200)
            :gen_tcp.close(socket)

          _ ->
            :ok
        end
      end)

    on_exit(fn ->
      Process.exit(acceptor, :kill)
      :gen_tcp.close(listen)
    end)

    port
  end

  test "a probe slower than the threshold is busy, not unhealthy, when work is queued" do
    start_queue()
    port = slow_listener(1_200)
    url = "http://127.0.0.1:#{port}"
    publish(url)
    hold(url)

    settled = probe(%{state(port, 5_000) | degraded_latency_ms: 500})

    assert settled.nodes.air.healthy
    assert settled.nodes.air.busy
    assert settled.nodes.air.latency_ms >= 500

    assert {:reply, {:ok, _}, _} =
             OllamaHealthChecker.handle_call({:best_node, :light, "air"}, self(), settled)
  end

  test "a slow probe with an empty queue is still unhealthy" do
    start_queue()
    port = slow_listener(1_200)

    settled = probe(%{state(port, 5_000) | degraded_latency_ms: 500})

    refute settled.nodes.air.healthy
    refute settled.nodes.air.busy
  end

  test "a busy node loses to an idle one when routing has a choice", %{port: port} do
    start_queue()
    url = "http://127.0.0.1:#{port}"
    publish(url)
    hold(url)

    settled = probe(state(port))

    other = %{
      url: "http://127.0.0.1:9",
      latency_ms: 40,
      last_probe_at: DateTime.utc_now(),
      healthy: true,
      busy: false,
      memory_pressure: nil,
      cpu_load: nil,
      enabled: true,
      explicit_only: false,
      default_model: nil,
      probe_model: "gemma3:1b"
    }

    both = %{settled | nodes: Map.put(settled.nodes, :mini, other)}

    # Both are healthy; the busy one has no latency to compare (nil == 0), so without
    # a penalty for "busy" it would have out-ranked the idle node and taken the turn.
    assert {:reply, {:ok, {"http://127.0.0.1:9", "ministral-3:3b"}}, _} =
             OllamaHealthChecker.handle_call({:best_node, :light, nil}, self(), both)
  end

  describe "NodeQueue.busy?/1" do
    test "answers true for a node with a holder, false for one it has never seen" do
      start_queue()

      url = "http://127.0.0.1:1"
      publish(url)

      refute NodeQueue.busy?(:air)
      refute NodeQueue.busy?("mini")

      hold(url)

      assert NodeQueue.busy?(:air)
      assert NodeQueue.busy?("air")
    end

    test "answers true when a request is waiting behind the slots" do
      start_queue(max_concurrency: 2, max_waiting: 1)
      url = "http://127.0.0.1:2"
      publish(url)
      hold(url)
      hold(url)

      test = self()

      waiter =
        spawn(fn ->
          NodeQueue.acquire(url, "waiting")
          send(test, :admitted)
        end)

      on_exit(fn -> Process.exit(waiter, :kill) end)

      wait_until(fn -> NodeQueue.status()[:air].waiting != [] end)

      # Two slots taken and a request queued behind them: still work in the machine.
      assert NodeQueue.busy?(:air)
    end
  end
end
