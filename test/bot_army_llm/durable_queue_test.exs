defmodule BotArmyLlm.DurableQueueTest do
  use ExUnit.Case, async: false
  @moduletag :core

  alias BotArmyLlm.{DurableJobs, JobRestorer, JobStore, TriageQueue}
  alias BotArmyLlm.NATS.Consumer

  setup do
    unless Process.whereis(JobStore), do: start_supervised!({JobStore, []})
    :ok
  end

  defp aged(job_id, field, ms_ago) do
    {:ok, entry} = JobStore.get(job_id)
    at = System.system_time(:millisecond) - ms_ago
    :ets.insert(:llm_job_store, {job_id, Map.put(entry, field, at)})
  end

  describe "a job that waits in the queue is not swept" do
    test "a pending job created long ago but touched recently survives the sweep" do
      id = JobStore.create(UUID.uuid4())
      aged(id, :inserted_at, 3 * 3_600_000)
      aged(id, :updated_at, 3 * 3_600_000)

      JobStore.touch(id, %{position: 5, depth: 9, lane: "interactive", waited_s: 10_800})

      assert JobStore.sweep() == 0
      assert {:ok, %{status: :pending}} = JobStore.get(id)
    end

    test "a job nobody has touched for longer than the ttl is swept" do
      id = JobStore.create(UUID.uuid4())
      aged(id, :updated_at, 2 * 3_600_000)

      assert JobStore.sweep() >= 1
      assert {:error, :not_found} = JobStore.get(id)
    end

    test "touch leaves a finished job alone" do
      id = JobStore.create(UUID.uuid4())
      JobStore.complete(id, %{"ok" => true})
      JobStore.touch(id, %{position: 1, depth: 1, lane: "urgent", waited_s: 0})

      assert {:ok, %{status: :completed, meta: meta}} = JobStore.get(id)
      refute Map.has_key?(meta, :queue)
    end
  end

  describe "the job status of a waiting job" do
    test "says where it stands and that it has not been forgotten" do
      id = JobStore.create(UUID.uuid4())
      JobStore.touch(id, %{position: 212, depth: 4570, lane: "interactive", waited_s: 840})

      reply = Consumer.job_status_response(%{"job_id" => id})

      assert reply["status"] == "pending"
      assert reply["queue"]["position"] == 212
      assert reply["queue"]["depth"] == 4570
      assert reply["queue"]["waited_s"] == 840
      assert is_binary(reply["queue"]["last_heartbeat_at"])
      assert reply["message"] =~ "212 of 4570"
      assert reply["message"] =~ "not been forgotten"
    end

    test "retry_after_ms grows with the line and is bounded" do
      a = JobStore.create(UUID.uuid4())
      b = JobStore.create(UUID.uuid4())
      c = JobStore.create(UUID.uuid4())
      JobStore.touch(a, %{position: 1, depth: 9, lane: "urgent", waited_s: 0})
      JobStore.touch(b, %{position: 100, depth: 9, lane: "urgent", waited_s: 0})
      JobStore.touch(c, %{position: 99_999, depth: 9, lane: "urgent", waited_s: 0})

      assert Consumer.job_status_response(%{"job_id" => a})["retry_after_ms"] == 30_000
      assert Consumer.job_status_response(%{"job_id" => b})["retry_after_ms"] == 400_000
      assert Consumer.job_status_response(%{"job_id" => c})["retry_after_ms"] == 600_000
    end

    test "a pending job the queue has not yet reported on has no queue fields" do
      id = JobStore.create(UUID.uuid4())
      reply = Consumer.job_status_response(%{"job_id" => id})

      assert reply["status"] == "pending"
      refute Map.has_key?(reply, "queue")
    end
  end

  describe "the queue's heartbeat" do
    defp start_queue(opts) do
      {:ok, pid} =
        TriageQueue.start_link(
          Keyword.merge(
            [name: nil, tick_ms: 0, slots: 0, dispatch: fn _ -> :ok end],
            opts
          )
        )

      pid
    end

    defp waiting(id, lane, test, attrs \\ %{}) do
      Map.merge(
        %{
          id: id,
          lane: lane,
          enqueued_at: System.system_time(:second) - 30,
          on_wait: fn info -> send(test, {:wait, id, info}) end
        },
        attrs
      )
    end

    test "tells each waiting item its place, the depth and how long it has waited" do
      q = start_queue(heartbeat_s: 60)
      TriageQueue.enqueue(q, waiting("bg", "background", self()))
      TriageQueue.enqueue(q, waiting("urg", "urgent", self()))
      TriageQueue.tick(q)

      assert_receive {:wait, "urg", %{position: 1, depth: 2, lane: "urgent", waited_s: w}}, 500
      assert w >= 30
      assert_receive {:wait, "bg", %{position: 2, depth: 2, lane: "background"}}, 500
    end

    test "does not repeat inside the interval" do
      q = start_queue(heartbeat_s: 3_600)
      TriageQueue.enqueue(q, waiting("a", "interactive", self()))
      TriageQueue.tick(q)
      assert_receive {:wait, "a", _}, 500

      TriageQueue.tick(q)
      refute_receive {:wait, "a", _}, 100
    end

    test "an item without on_wait is simply skipped" do
      q = start_queue(heartbeat_s: 60)
      TriageQueue.enqueue(q, %{id: "quiet", lane: "interactive", enqueued_at: 1})
      assert %{depth: 1} = TriageQueue.tick(q)
    end

    test "a callback that raises does not stop the queue" do
      q = start_queue(heartbeat_s: 60)

      TriageQueue.enqueue(q, %{
        id: "bad",
        lane: "interactive",
        enqueued_at: 1,
        on_wait: fn _ -> raise "boom" end
      })

      ExUnit.CaptureLog.capture_log(fn ->
        TriageQueue.tick(q)
        Process.sleep(50)
      end)

      assert %{depth: 1} = TriageQueue.status(q)
    end
  end

  describe "by_caller" do
    test "the status names who the waiting items came from, most first" do
      q = start_queue([])
      now = System.system_time(:second)

      for {id, caller} <- [
            {"1", "rss_polling@air"},
            {"2", "rss_polling@air"},
            {"3", "rss_polling@air"},
            {"4", "claude_bridge@air"},
            {"5", nil}
          ] do
        TriageQueue.enqueue(q, %{id: id, lane: "interactive", enqueued_at: now, caller: caller})
      end

      by_caller = TriageQueue.status(q).by_caller
      assert by_caller == %{"rss_polling@air" => 3, "claude_bridge@air" => 1, "unknown" => 1}
    end

    test "only the ten biggest are shown" do
      q = start_queue([])
      now = System.system_time(:second)

      for n <- 1..15 do
        TriageQueue.enqueue(q, %{
          id: "#{n}",
          lane: "interactive",
          enqueued_at: now,
          caller: "c#{n}"
        })
      end

      assert map_size(TriageQueue.status(q).by_caller) == 10
    end

    test "build_item carries the stamped caller" do
      item =
        BotArmyLlm.TriageAdmission.build_item(
          %{"request_id" => "r", "_caller" => "sieve@air"},
          "background",
          fn -> :ok end
        )

      assert item.caller == "sieve@air"
    end
  end

  describe "cancel" do
    test "takes a waiting item out of the queue" do
      q = start_queue([])
      TriageQueue.enqueue(q, %{id: "j1", lane: "interactive", enqueued_at: 1})

      assert :ok = TriageQueue.cancel(q, "j1")
      assert %{depth: 0} = TriageQueue.status(q)
      assert {:error, :not_waiting} = TriageQueue.cancel(q, "j1")
    end

    test "llm.job.cancel answers cancelled and fails the job in the store" do
      q = start_queue([])
      TriageQueue.enqueue(q, %{id: "j2", lane: "interactive", enqueued_at: 1})
      JobStore.create("j2")

      assert %{"ok" => true, "status" => "cancelled", "job_id" => "j2"} =
               Consumer.job_cancel_response(%{"job_id" => "j2"}, q)

      assert {:ok, %{status: :failed, error: "cancelled"}} = JobStore.get("j2")
      assert %{depth: 0} = TriageQueue.status(q)
    end

    test "a job that is not waiting is refused by name" do
      q = start_queue([])

      assert %{"ok" => false, "error" => "not_waiting"} =
               Consumer.job_cancel_response(%{"job_id" => "never-queued"}, q)
    end

    test "no job id is refused" do
      assert %{"ok" => false, "error" => "missing_job_id"} = Consumer.job_cancel_response(%{})
    end

    test "llm.job.cancel is advertised and subscribed" do
      assert "llm.job.cancel" in Consumer.subscription_subjects()
      assert Enum.any?(Consumer.advertised_subjects(), &(&1 == "llm.job.cancel"))
    end
  end

  describe "the job record without a database" do
    test "every call degrades to :error and never raises" do
      Application.put_env(:bot_army_llm, :durable_jobs_node, "air")
      on_exit(fn -> Application.delete_env(:bot_army_llm, :durable_jobs_node) end)
      refute DurableJobs.available?()
      assert :error = DurableJobs.record("j", "llm.request.chat", "interactive", %{})
      assert :error = DurableJobs.finish("j", "completed")
      assert :error = DurableJobs.pending()
      assert :error = DurableJobs.mark_started("j")
    end

    test "restore reports :error when the record cannot be read" do
      Application.put_env(:bot_army_llm, :durable_jobs_node, "air")
      on_exit(fn -> Application.delete_env(:bot_army_llm, :durable_jobs_node) end)
      assert :error = Consumer.restore_jobs()
    end
  end

  describe "the restorer" do
    # It may already have ended before the monitor is set (noproc), which is also an end.
    defp assert_ended(pid) do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, _, _, reason}, 1_000
      assert reason in [:normal, :noproc]
    end

    test "ends when the record has nothing pending" do
      {:ok, pid} =
        JobRestorer.start_link(restore: fn -> {:ok, %{restored: 0, failed: 0}} end)

      assert_ended(pid)
    end

    test "tries again when the database is not up yet, then ends" do
      {:ok, calls} = Agent.start_link(fn -> 0 end)

      restore = fn ->
        case Agent.get_and_update(calls, &{&1 + 1, &1 + 1}) do
          n when n < 3 -> :error
          _ -> {:ok, %{restored: 2, failed: 0}}
        end
      end

      {:ok, pid} = JobRestorer.start_link(restore: restore, retry_ms: 10)
      assert_ended(pid)
      assert Agent.get(calls, & &1) == 3
    end

    test "gives up after its attempts and says so" do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          {:ok, pid} =
            JobRestorer.start_link(restore: fn -> :error end, attempts: 2, retry_ms: 10)

          assert_ended(pid)
        end)

      assert log =~ "could not be read"
    end
  end
end
