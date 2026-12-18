defmodule BotArmyLlm.LocalQueueProgressTest do
  use ExUnit.Case, async: false
  @moduletag :core

  alias BotArmyLibraryRuntime.Progress
  alias BotArmyLlm.LocalQueueManager

  setup do
    Progress.clear()
    on_exit(&Progress.clear/0)
    :ok
  end

  test "a submission reports depth but no progress, a completion reports both" do
    base = LocalQueueManager.pending_count()

    LocalQueueManager.increment()
    LocalQueueManager.increment()
    assert LocalQueueManager.pending_count() == base + 2
    assert Progress.snapshot() == nil

    LocalQueueManager.decrement()
    assert LocalQueueManager.pending_count() == base + 1

    progress = Progress.snapshot()
    assert is_binary(progress["last_progress_at"])
    assert progress["workers"]["llm_lane"]["queue_depth"] == base + 1
    assert progress["queue_depth"] == base + 1

    LocalQueueManager.decrement()
    assert LocalQueueManager.pending_count() == base
  end

  test "a pile-up with no completion leaves the old progress time but a growing depth" do
    base = LocalQueueManager.pending_count()
    LocalQueueManager.increment()
    LocalQueueManager.decrement()
    assert LocalQueueManager.pending_count() == base
    stamp = Progress.snapshot()["last_progress_at"]

    LocalQueueManager.increment()
    LocalQueueManager.increment()
    assert LocalQueueManager.pending_count() == base + 2

    progress = Progress.snapshot()
    assert progress["last_progress_at"] == stamp
    assert progress["queue_depth"] == base + 2

    LocalQueueManager.decrement()
    LocalQueueManager.decrement()
    assert LocalQueueManager.pending_count() == base
  end
end
