defmodule BotArmyLlm.TriageQueueTest do
  # NOT async: two tests below write the global :provider_chain app env, which
  # BotArmyLlm.ProviderReachTest asserts on from its own process. Measured
  # 2026-12-17: that file's "a proxy that can serve answers as it always did"
  # failed inside `make push`, then passed three times in isolation and twice in
  # the full suite — a race, reported as a regression in the module under test.
  # The setup below restores the key instead of deleting it, so this file also
  # stops wiping a chain another suite had configured.
  use ExUnit.Case, async: false
  @moduletag :core

  alias BotArmyLlm.TriageQueue

  @now 1_700_000_000

  setup do
    saved = Application.fetch_env(:bot_army_llm, :provider_chain)

    on_exit(fn ->
      case saved do
        {:ok, chain} -> Application.put_env(:bot_army_llm, :provider_chain, chain)
        :error -> Application.delete_env(:bot_army_llm, :provider_chain)
      end
    end)

    :ok
  end

  defp start(opts \\ []) do
    test = self()
    dispatch = fn item -> send(test, {:dispatched, item.id}) end
    clock = fn _unit -> @now end

    {:ok, pid} =
      TriageQueue.start_link(
        Keyword.merge([name: nil, dispatch: dispatch, clock: clock, tick_ms: 0, slots: 2], opts)
      )

    pid
  end

  defp item(id, lane, attrs \\ %{}) do
    Map.merge(%{id: id, lane: lane, enqueued_at: @now}, attrs)
  end

  test "starting the queue says so, with its mode and slots" do
    log =
      ExUnit.CaptureLog.capture_log(fn ->
        start(mode: :cloud, auto_mode: true, slots: 3, breaker_state: fn _ -> :closed end)
      end)

    assert log =~ "[TriageQueue] started: mode=cloud auto_mode=true slots=3"
  end

  test "a tick dispatches the top-ranked items up to the free slots and keeps the rest" do
    q = start()
    TriageQueue.enqueue(q, item("bg", "background"))
    TriageQueue.enqueue(q, item("int", "interactive"))
    TriageQueue.enqueue(q, item("urg", "urgent"))

    status = TriageQueue.tick(q)

    assert_receive {:dispatched, "urg"}
    assert_receive {:dispatched, "int"}
    refute_received {:dispatched, "bg"}
    assert status.depth == 1
    assert status.last_tick_at == @now
  end

  test "in-flight work holds slots until it completes" do
    q = start(slots: 1)
    TriageQueue.enqueue(q, item("a", "interactive"))
    TriageQueue.enqueue(q, item("b", "interactive"))

    TriageQueue.tick(q)
    assert_receive {:dispatched, "a"}
    refute_received {:dispatched, "b"}

    # the dispatch task casts :done when it returns; a second tick then has a free slot
    Process.sleep(20)
    TriageQueue.tick(q)
    assert_receive {:dispatched, "b"}
  end

  test "triage mode holds cloud-only work and reports it as waiting" do
    q = start()
    TriageQueue.set_mode(q, :triage)
    TriageQueue.enqueue(q, item("cloud", "urgent", %{cloud_only: true}))
    TriageQueue.enqueue(q, item("local", "background"))

    status = TriageQueue.tick(q)

    assert_receive {:dispatched, "local"}
    refute_received {:dispatched, "cloud"}
    assert status.waiting_for_cloud == 1
    assert status.depth == 1
  end

  test "by default the queue runs each item's own work" do
    test = self()
    {:ok, q} = TriageQueue.start_link(name: nil, clock: fn _ -> @now end, tick_ms: 0, slots: 1)
    TriageQueue.enqueue(q, item("w", "interactive", %{work: fn -> send(test, :ran) end}))
    TriageQueue.tick(q)
    assert_receive :ran
  end

  defp scripted_probe(states) do
    {:ok, agent} = Agent.start_link(fn -> states end)

    fn ->
      Agent.get_and_update(agent, fn
        [next | rest] -> {next, rest}
        [] -> {[:closed], []}
      end)
    end
  end

  test "automatic mode goes to triage after two ticks of no closed cloud breaker, and back after two closed" do
    # The first reading is the startup read, so the tick readings start one step later.
    probe =
      scripted_probe([
        [:closed, :open, :open],
        [:open, :open, :open],
        [:open, :open, :open],
        [:closed, :open, :open],
        [:closed, :open, :open]
      ])

    q = start(auto_mode: true, cloud_probe: probe)

    assert TriageQueue.tick(q).mode == :cloud
    assert TriageQueue.tick(q).mode == :triage
    assert TriageQueue.tick(q).mode == :triage
    assert TriageQueue.tick(q).mode == :cloud
  end

  test "a single flap does not toggle the mode" do
    # The first reading is the startup read: a closed cloud breaker starts the queue in cloud.
    probe =
      scripted_probe([
        [:closed, :open, :open],
        [:open, :open, :open],
        [:closed, :open, :open],
        [:open, :open, :open]
      ])

    q = start(auto_mode: true, cloud_probe: probe)

    for _ <- 1..3, do: TriageQueue.tick(q)
    assert TriageQueue.status(q).mode == :cloud
  end

  describe "a pinned mode" do
    test "pinning triage holds triage while every cloud breaker is closed, and says so" do
      q = start(auto_mode: true, cloud_probe: fn -> [:closed, :closed] end)

      assert :ok = TriageQueue.pin(q, :triage)

      for _ <- 1..4, do: TriageQueue.tick(q)
      status = TriageQueue.status(q)
      assert status.mode == :triage
      assert status.pin == :triage
    end

    test "pinning cloud holds cloud while every cloud breaker is open" do
      q = start(auto_mode: true, cloud_probe: fn -> [:open, :open] end)

      assert :ok = TriageQueue.pin(q, :cloud)

      for _ <- 1..4, do: TriageQueue.tick(q)
      assert TriageQueue.status(q).mode == :cloud
    end

    test "a pin takes effect at once, not on the next tick" do
      q = start(auto_mode: true, cloud_probe: fn -> [:closed] end)

      TriageQueue.pin(q, :triage)
      assert TriageQueue.status(q).mode == :triage
    end

    test "auto clears the pin and the breakers decide again, after their usual two ticks" do
      q = start(auto_mode: true, cloud_probe: fn -> [:closed] end)
      TriageQueue.pin(q, :triage)

      assert :ok = TriageQueue.pin(q, :auto)
      assert TriageQueue.status(q).pin == nil

      assert TriageQueue.tick(q).mode == :triage
      assert TriageQueue.tick(q).mode == :cloud
    end

    test "a pinned triage queue holds cloud-only work" do
      q = start(auto_mode: true, cloud_probe: fn -> [:closed] end)
      TriageQueue.pin(q, :triage)
      TriageQueue.enqueue(q, item("needs-cloud", "interactive", %{cloud_only: true}))

      status = TriageQueue.tick(q)
      assert status.waiting_for_cloud == 1
      refute_received {:dispatched, "needs-cloud"}
    end

    test "a queue started with a pin holds it, and an unpinned one reports none" do
      assert TriageQueue.status(
               start(pin: :triage, auto_mode: true, cloud_probe: fn -> [:closed] end)
             ).pin ==
               :triage

      assert TriageQueue.status(start()).pin == nil
    end

    test "an unknown mode is refused and changes nothing" do
      q = start(auto_mode: true, cloud_probe: fn -> [:closed] end)

      assert {:error, {:unknown_mode, :sideways}} = TriageQueue.pin(q, :sideways)
      assert TriageQueue.status(q).pin == nil
    end
  end

  test "a claim is won once and is not released by the answer going out" do
    q = start()
    assert TriageQueue.claim(q, "r1", :dispatch)
    refute TriageQueue.claim(q, "r1", :ack)
  end

  test "claims older than an hour are pruned on a tick" do
    {:ok, clock} = Agent.start_link(fn -> @now end)

    {:ok, q} =
      TriageQueue.start_link(
        name: nil,
        clock: fn _ -> Agent.get(clock, & &1) end,
        tick_ms: 0,
        slots: 0
      )

    assert TriageQueue.claim(q, "old", :dispatch)
    Agent.update(clock, &(&1 + 3_601))
    TriageQueue.tick(q)
    assert TriageQueue.claim(q, "old", :ack)
  end

  test "status reports depth by lane and the oldest wait" do
    q = start(slots: 0)
    TriageQueue.enqueue(q, item("old", "background", %{enqueued_at: @now - 600}))
    TriageQueue.enqueue(q, item("new", "interactive"))

    status = TriageQueue.status(q)
    assert status.depth == 2
    assert status.by_lane == %{"urgent" => 0, "interactive" => 1, "background" => 1}
    assert status.oldest_wait_s == 600
  end

  test "background items beyond the bound are shed, and the count is kept" do
    q = start(slots: 0, shed_bound: 2)
    for n <- 1..4, do: TriageQueue.enqueue(q, item("bg#{n}", "background"))

    status = TriageQueue.tick(q)
    assert status.depth == 2
    assert status.shed_total == 2
  end

  describe "an item whose caller will not wait" do
    defp clocked(start_at) do
      {:ok, agent} = Agent.start_link(fn -> start_at end)
      {agent, fn _unit -> Agent.get(agent, & &1) end}
    end

    test "is removed at its expiry and told so, and never dispatched" do
      {clock_agent, clock} = clocked(@now)
      q = start(clock: clock, slots: 0)
      test = self()

      TriageQueue.enqueue(
        q,
        item("sync", "interactive", %{
          expires_at: @now + 30,
          on_expire: fn -> send(test, {:expired, "sync"}) end
        })
      )

      TriageQueue.tick(q)
      refute_received {:expired, "sync"}

      Agent.update(clock_agent, fn _ -> @now + 30 end)
      status = TriageQueue.tick(q)

      assert_receive {:expired, "sync"}
      assert status.depth == 0
      assert status.expired_total == 1
      refute_received {:dispatched, "sync"}
    end

    test "an item without an expiry waits as long as it takes" do
      {clock_agent, clock} = clocked(@now)
      q = start(clock: clock, slots: 0)

      TriageQueue.enqueue(q, item("job", "interactive"))
      Agent.update(clock_agent, fn _ -> @now + 86_400 end)

      assert TriageQueue.tick(q).depth == 1
    end

    test "one that is dispatched before its expiry is not expired afterwards" do
      {clock_agent, clock} = clocked(@now)
      q = start(clock: clock)
      test = self()

      TriageQueue.enqueue(
        q,
        item("fast", "interactive", %{
          expires_at: @now + 30,
          on_expire: fn -> send(test, {:expired, "fast"}) end
        })
      )

      TriageQueue.tick(q)
      assert_receive {:dispatched, "fast"}
      Agent.update(clock_agent, fn _ -> @now + 60 end)
      TriageQueue.tick(q)
      refute_received {:expired, "fast"}
    end
  end

  describe "kick on enqueue" do
    # A dispatch that holds its slot for a while, like a model generating.
    defp holding(ms) do
      test = self()

      fn item ->
        send(test, {:dispatched, item.id})
        Process.sleep(ms)
      end
    end

    test "off (the default), an item waits for the tick" do
      q = start()
      TriageQueue.enqueue(q, item("a", "interactive"))
      refute_receive {:dispatched, "a"}, 50
    end

    test "on, an item that finds a free slot runs at once" do
      q = start(kick: true)
      TriageQueue.enqueue(q, item("a", "interactive"))
      assert_receive {:dispatched, "a"}, 200
    end

    test "on, an item that finds no free slot still waits, and runs when one frees" do
      q = start(kick: true, slots: 1, dispatch: holding(150))
      TriageQueue.enqueue(q, item("a", "interactive"))
      TriageQueue.enqueue(q, item("b", "interactive"))
      assert_receive {:dispatched, "a"}, 200
      refute_receive {:dispatched, "b"}, 50
      Process.sleep(200)
      TriageQueue.tick(q)
      assert_receive {:dispatched, "b"}, 200
    end

    test "on, a higher lane arriving does not displace a running item, it goes first in line" do
      q = start(kick: true, slots: 1, dispatch: holding(150))
      TriageQueue.enqueue(q, item("bg", "background"))
      assert_receive {:dispatched, "bg"}, 200
      TriageQueue.enqueue(q, item("low", "background"))
      TriageQueue.enqueue(q, item("urg", "urgent"))
      refute_receive {:dispatched, "urg"}, 50
      Process.sleep(200)
      TriageQueue.tick(q)
      assert_receive {:dispatched, "urg"}, 200
      refute_received {:dispatched, "low"}
    end
  end

  describe "probing open cloud breakers in triage" do
    test "in triage, an open cloud breaker is probed on a tick, and a closed one is not" do
      test = self()

      q =
        start(
          mode: :triage,
          breaker_state: fn
            :openrouter -> :open
            _other -> :closed
          end,
          probe: fn provider -> send(test, {:probed, provider}) end
        )

      TriageQueue.tick(q)

      assert_receive {:probed, :openrouter}
      refute_received {:probed, :blackbox}
      refute_received {:probed, :anthropic}
    end

    test "in cloud mode, no breaker is probed by the queue" do
      test = self()

      q =
        start(
          mode: :cloud,
          breaker_state: fn _ -> :open end,
          probe: fn provider -> send(test, {:probed, provider}) end
        )

      TriageQueue.tick(q)

      refute_receive {:probed, _}, 50
    end

    test "a probe that is already in flight (half-open) is not started again" do
      test = self()

      q =
        start(
          mode: :triage,
          breaker_state: fn _ -> :half_open end,
          probe: fn provider -> send(test, {:probed, provider}) end
        )

      TriageQueue.tick(q)

      refute_receive {:probed, _}, 50
    end
  end

  describe "starting from the breakers, and the providers the queue watches" do
    test "a restart with every cloud breaker open starts in triage, not in the configured cloud default" do
      q =
        start(
          auto_mode: true,
          cloud_providers: [:openrouter, :anthropic],
          breaker_state: fn _ -> :open end
        )

      assert %{mode: :triage, cloud_breakers: %{"openrouter" => "open", "anthropic" => "open"}} =
               TriageQueue.status(q)
    end

    test "a restart with one cloud breaker closed starts in cloud" do
      q =
        start(
          auto_mode: true,
          cloud_providers: [:openrouter, :anthropic],
          breaker_state: fn
            :anthropic -> :closed
            _ -> :open
          end
        )

      assert %{mode: :cloud} = TriageQueue.status(q)
    end

    test "only the providers in the configured chain are watched" do
      q =
        start(
          auto_mode: true,
          cloud_providers: [:anthropic],
          breaker_state: fn _ -> :closed end
        )

      assert %{cloud_breakers: %{"anthropic" => "closed"} = breakers} = TriageQueue.status(q)
      assert map_size(breakers) == 1
    end

    test "the breaker the cloud lane trips for ollama.com models is watched when the chain has ollama" do
      Application.put_env(:bot_army_llm, :provider_chain, [:ollama, :anthropic])

      q = start(auto_mode: true, breaker_state: fn _ -> :closed end)

      assert %{cloud_breakers: breakers} = TriageQueue.status(q)
      assert breakers |> Map.keys() |> Enum.sort() == ["anthropic", "ollama_cloud"]
    end

    test "no probe is sent to :ollama_cloud, because a probe there would be an ollama.com call" do
      Application.put_env(:bot_army_llm, :provider_chain, [:ollama, :blackbox])
      test_pid = self()

      q =
        start(
          auto_mode: true,
          breaker_state: fn _ -> :open end,
          breaker_allow: fn _ -> {:open, 4_000} end,
          probe: fn provider -> send(test_pid, {:probed, provider}) end
        )

      TriageQueue.tick(q)

      assert_receive {:probed, :blackbox}, 500
      refute_receive {:probed, :ollama_cloud}, 200
    end

    test "an :ollama_cloud breaker that is open and not yet due holds cloud work" do
      q =
        start(
          auto_mode: true,
          cloud_providers: [:ollama_cloud],
          breaker_state: fn _ -> :open end,
          breaker_allow: fn _ -> {:open, 4_000} end
        )

      assert %{mode: :triage} = TriageQueue.status(q)
    end

    test "an :ollama_cloud breaker past its half-open timeout opens the lane, so traffic can be the trial" do
      q =
        start(
          auto_mode: true,
          cloud_providers: [:ollama_cloud],
          breaker_state: fn _ -> :open end,
          breaker_allow: fn _ -> :ok end
        )

      assert %{mode: :cloud, cloud_breakers: %{"ollama_cloud" => "open"}} = TriageQueue.status(q)
    end

    test "the mode follows the window, not the stale state, on a later tick" do
      # Linked to this test, so it dies with the test process — no on_exit stop (that would run after
      # the link has already killed it).
      {:ok, due} = Agent.start_link(fn -> false end)

      q =
        start(
          auto_mode: true,
          to_cloud_after: 1,
          cloud_providers: [:ollama_cloud],
          breaker_state: fn _ -> :open end,
          breaker_allow: fn _ ->
            if Agent.get(due, & &1), do: :ok, else: {:open, 1_000}
          end
        )

      assert %{mode: :triage} = TriageQueue.status(q)

      Agent.update(due, fn _ -> true end)
      TriageQueue.tick(q)

      assert %{mode: :cloud} = TriageQueue.status(q)
    end
  end

  describe "a slot is released when its dispatch cannot complete" do
    defp blocked(test) do
      fn item ->
        send(test, {:running, item.id, self()})
        Process.sleep(:infinity)
      end
    end

    test "a dispatch killed from outside frees its slot and is counted as lost" do
      q = start(slots: 1, dispatch: blocked(self()))
      TriageQueue.enqueue(q, item("a", "interactive"))
      TriageQueue.enqueue(q, item("b", "interactive"))
      TriageQueue.tick(q)
      assert_receive {:running, "a", pid}
      assert TriageQueue.status(q).in_flight == 1

      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, _, _, _}

      assert %{in_flight: 0, lost_total: 1} = TriageQueue.status(q)
      TriageQueue.tick(q)
      assert_receive {:running, "b", _}
    end

    test "a dispatch that crashes frees its slot" do
      q = start(slots: 1, dispatch: fn _ -> raise "boom" end)
      TriageQueue.enqueue(q, item("a", "interactive"))

      ExUnit.CaptureLog.capture_log(fn ->
        TriageQueue.tick(q)
        Process.sleep(50)
      end)

      assert %{in_flight: 0, lost_total: 1} = TriageQueue.status(q)
    end

    test "a dispatch that returns normally is not lost" do
      q = start(slots: 1)
      TriageQueue.enqueue(q, item("a", "interactive"))
      TriageQueue.tick(q)
      Process.sleep(30)
      assert %{in_flight: 0, lost_total: 0} = TriageQueue.status(q)
    end

    test "a lost dispatch runs the item's on_lost with the reason" do
      test = self()
      q = start(slots: 1, dispatch: blocked(test))

      TriageQueue.enqueue(
        q,
        item("a", "interactive", %{on_lost: fn reason -> send(test, {:lost, reason}) end})
      )

      TriageQueue.tick(q)
      assert_receive {:running, "a", pid}
      Process.exit(pid, :kill)
      assert_receive {:lost, :killed}
    end

    test "a dispatch still running past the timeout is killed and its slot released" do
      test = self()
      {:ok, clock} = Agent.start_link(fn -> @now end)
      now = fn _unit -> Agent.get(clock, & &1) end

      q = start(slots: 1, clock: now, dispatch_timeout_s: 60, dispatch: blocked(test))

      TriageQueue.enqueue(
        q,
        item("a", "interactive", %{on_lost: fn reason -> send(test, {:lost, reason}) end})
      )

      TriageQueue.tick(q)
      assert_receive {:running, "a", pid}
      ref = Process.monitor(pid)

      Agent.update(clock, &(&1 + 59))
      assert %{in_flight: 1} = TriageQueue.tick(q)
      refute_received {:lost, _}

      Agent.update(clock, &(&1 + 1))
      assert %{in_flight: 0, lost_total: 1} = TriageQueue.tick(q)
      assert_receive {:DOWN, ^ref, _, _, :killed}
      assert_receive {:lost, :timeout}
    end
  end
end
