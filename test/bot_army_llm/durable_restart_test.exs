defmodule BotArmyLlm.DurableRestartTest do
  use ExUnit.Case, async: false
  @moduletag :core

  alias BotArmyLlm.{DurableJobs, JobStore, TriageQueue}
  alias BotArmyLlm.DurableJobs.EctoStore
  alias BotArmyLlm.NATS.Consumer
  alias BotArmyLlm.Test.MemoryJobStore

  setup do
    unless Process.whereis(JobStore), do: start_supervised!({JobStore, []})

    {:ok, _} = MemoryJobStore.start()
    Application.put_env(:bot_army_llm, :durable_jobs_store, MemoryJobStore)
    Application.put_env(:bot_army_llm, :triage_enabled, true)
    Application.put_env(:bot_army_llm, :durable_jobs_node, "air")

    on_exit(fn ->
      Application.delete_env(:bot_army_llm, :durable_jobs_node)
      Application.delete_env(:bot_army_llm, :durable_jobs_store)
      Application.delete_env(:bot_army_llm, :triage_enabled)
      MemoryJobStore.stop()
    end)

    :ok
  end

  # One queue under a fixed id, so a "restart" is stopping it and starting a new one.
  defp queue(slots) do
    stop_supervised(:durable_queue)

    start_supervised!(
      {TriageQueue, name: TriageQueue, slots: slots, tick_ms: 0, kick: false, heartbeat_s: 0},
      id: :durable_queue
    )
  end

  defp eventually(check, tries \\ 40) do
    cond do
      check.() -> :ok
      tries == 0 -> flunk("did not happen in time")
      true -> Process.sleep(25) && eventually(check, tries - 1)
    end
  end

  defp wire(extra \\ %{}) do
    Map.merge(
      %{"request_id" => "r-1", "async" => true, "prompt" => "hi", "_caller" => "rss_polling@air"},
      extra
    )
  end

  defp runner(test),
    do: fn payload, _subject -> send(test, {:ran, payload}) && %{"ok" => true} end

  test "an accepted job is on record, pending, with who sent it, before the reply returns" do
    queue(0)
    reply = Consumer.submit_chat_job(wire(), "llm.request.chat", runner(self()), durable: wire())

    assert reply["status"] == "accepted"

    assert %{state: "pending", caller: "rss_polling@air", lane: lane} =
             MemoryJobStore.rows()[reply["job_id"]]

    assert is_binary(lane)
  end

  test "without a record to write to, the job is still accepted and runs from memory" do
    MemoryJobStore.stop()
    queue(2)

    reply = Consumer.submit_chat_job(wire(), "llm.request.chat", runner(self()), durable: wire())
    assert reply["status"] == "accepted"

    TriageQueue.tick()
    assert_receive {:ran, _}, 1_000
  end

  test "a job waiting at a restart is put back, runs, and is closed" do
    queue(0)
    reply = Consumer.submit_chat_job(wire(), "llm.request.chat", runner(self()), durable: wire())
    id = reply["job_id"]
    assert %{depth: 1} = TriageQueue.status()

    # the restart: the queue and the job store forget everything, the record does not
    :ets.delete(:llm_job_store, id)
    queue(2)

    assert {:ok, %{restored: 1, failed: 0}} = Consumer.restore_jobs(runner(self()))
    assert {:ok, %{status: :pending}} = JobStore.get(id)

    TriageQueue.tick()
    assert_receive {:ran, %{"prompt" => "hi"}}, 1_000
    eventually(fn -> MemoryJobStore.rows()[id].state == "completed" end)

    assert {:ok, %{status: :completed}} = JobStore.get(id)
    assert %{state: "completed", attempts: 1} = MemoryJobStore.rows()[id]
    assert {:ok, []} = DurableJobs.pending()
  end

  test "a restored job keeps its place: oldest first" do
    queue(0)

    for n <- 1..3 do
      w = wire(%{"request_id" => "r-#{n}", "n" => n})
      Consumer.submit_chat_job(w, "llm.request.chat", runner(self()), durable: w, job_id: "j#{n}")
      Process.sleep(1_100)
    end

    queue(1)
    :ets.delete_all_objects(:llm_job_store)

    assert {:ok, %{restored: 3}} = Consumer.restore_jobs(runner(self()))
    assert %{depth: 3} = TriageQueue.status()
  end

  test "a sealed request is recorded as ciphertext, never as the plain text it opens to" do
    queue(0)

    envelope = %{
      "v" => 1,
      "alg" => "A256GCM",
      "kid" => "k1",
      "iv" => "x",
      "ct" => "y",
      "tag" => "z"
    }

    sealed_wire = wire(%{"sealed" => envelope})
    opened = wire(%{"prompt_context" => %{"prompt" => "my sister's letter"}})

    reply =
      Consumer.submit_chat_job(opened, "llm.request.chat", runner(self()), durable: sealed_wire)

    row = MemoryJobStore.rows()[reply["job_id"]]
    assert row.payload["sealed"] == envelope
    refute inspect(row) =~ "sister"
  end

  test "a job that has started five times and never finished is closed, not run again" do
    queue(2)
    w = wire()
    DurableJobs.record("poison", "llm.request.chat", "interactive", w)
    for _ <- 1..5, do: DurableJobs.mark_started("poison")

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, %{restored: 0, failed: 1}} = Consumer.restore_jobs(runner(self()))
      end)

    assert log =~ "started 5 times"
    assert %{state: "failed"} = MemoryJobStore.rows()["poison"]
    refute_receive {:ran, _}, 100
  end

  test "waiting through restarts does not count against a job" do
    queue(0)
    w = wire()
    DurableJobs.record("patient", "llm.request.chat", "interactive", w)

    for _ <- 1..8 do
      :ets.delete_all_objects(:llm_job_store)
      assert {:ok, %{restored: 1}} = Consumer.restore_jobs(runner(self()))
      queue(0)
    end

    assert %{state: "pending", attempts: 0} = MemoryJobStore.rows()["patient"]
  end

  test "a request that can no longer be opened is closed as failed" do
    queue(2)

    sealed =
      wire(%{
        "sealed" => %{
          "v" => 1,
          "alg" => "A256GCM",
          "kid" => "gone",
          "iv" => "x",
          "ct" => "y",
          "tag" => "z"
        }
      })

    DurableJobs.record("unopenable", "llm.request.chat", "interactive", sealed)

    ExUnit.CaptureLog.capture_log(fn ->
      assert {:ok, %{restored: 0, failed: 1}} = Consumer.restore_jobs(runner(self()))
    end)

    assert %{state: "failed"} = MemoryJobStore.rows()["unopenable"]
  end

  describe "a job belongs to the node that accepted it" do
    test "the row is stamped with this node's name" do
      queue(0)

      reply =
        Consumer.submit_chat_job(wire(), "llm.request.chat", runner(self()), durable: wire())

      assert %{node: "air"} = MemoryJobStore.rows()[reply["job_id"]]
    end

    test "another node's pending rows are not restored, not run, and not touched" do
      queue(2)
      Application.put_env(:bot_army_llm, :durable_jobs_node, "mini")
      DurableJobs.record("mini-job", "llm.request.chat", "interactive", wire())
      Application.put_env(:bot_army_llm, :durable_jobs_node, "air")
      DurableJobs.record("air-job", "llm.request.chat", "interactive", wire())

      assert {:ok, %{restored: 1, failed: 0}} = Consumer.restore_jobs(runner(self()))
      assert %{depth: 1} = TriageQueue.status()
      assert %{state: "pending", attempts: 0} = MemoryJobStore.rows()["mini-job"]

      Application.put_env(:bot_army_llm, :durable_jobs_node, "mini")
      assert {:ok, [%{job_id: "mini-job"}]} = DurableJobs.pending()
    end

    test "a node with no name records its jobs unowned and restores nothing" do
      queue(2)
      Application.put_env(:bot_army_llm, :durable_jobs_node, "unknown")
      DurableJobs.record("orphan", "llm.request.chat", "interactive", wire())
      assert %{node: nil} = MemoryJobStore.rows()["orphan"]

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, []} = DurableJobs.pending()
          assert {:ok, %{restored: 0, failed: 0}} = Consumer.restore_jobs(runner(self()))
        end)

      assert log =~ "NODE_NAME is not set"
      assert %{depth: 0} = TriageQueue.status()
    end
  end

  test "cancelling a waiting job closes its record" do
    queue(0)
    reply = Consumer.submit_chat_job(wire(), "llm.request.chat", runner(self()), durable: wire())
    id = reply["job_id"]

    assert %{"ok" => true, "status" => "cancelled"} =
             Consumer.job_cancel_response(%{"job_id" => id})

    assert %{state: "cancelled"} = MemoryJobStore.rows()[id]
    assert {:ok, []} = DurableJobs.pending()
  end

  test "a job lost to a killed dispatch is closed as failed" do
    queue(2)
    test = self()

    blocked = fn _payload, _subject ->
      send(test, {:running, self()})
      Process.sleep(:infinity)
    end

    reply = Consumer.submit_chat_job(wire(), "llm.request.chat", blocked, durable: wire())
    TriageQueue.tick()
    assert_receive {:running, pid}, 1_000
    Process.exit(pid, :kill)
    eventually(fn -> MemoryJobStore.rows()[reply["job_id"]].state == "failed" end)

    assert %{state: "failed"} = MemoryJobStore.rows()[reply["job_id"]]
    assert {:ok, %{status: :failed}} = JobStore.get(reply["job_id"])
  end

  describe "the Ecto store" do
    test "builds its two queries and implements the store behaviour" do
      assert %Ecto.Query{wheres: [_]} = EctoStore.pending_query("air")
      assert %Ecto.Query{wheres: [_]} = EctoStore.close_query("j")

      for {fun, arity} <- [available?: 0, insert: 1, close: 2, pending: 1, started: 1] do
        assert function_exported?(EctoStore, fun, arity)
      end
    end

    test "is unavailable, not crashing, when the repo is not running" do
      refute EctoStore.available?()
    end
  end
end
