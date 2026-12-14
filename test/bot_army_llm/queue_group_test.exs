defmodule BotArmyLlm.QueueGroupTest do
  use ExUnit.Case, async: true

  alias BotArmyLlm.NATS.Consumer

  # Measured 2026-12-14: one publish to `llm.response.parse` produced two
  # `events.llm.response.parsed` frames, `source_node` `llm_proxy@abby-air` and
  # `llm_proxy@the-chosen-legend`, and GTD created two tasks from one inbox item.
  # Both nodes believed they were primary (each node's lease store is its own),
  # so LeaderElection could not stop it. The queue group is what makes the fleet
  # share a subject instead of multiplying it.

  test "a subject with a shared side effect is subscribed through a queue group" do
    for subject <- ["llm.response.parse", "llm.rag.index", "llm.skill.execute"] do
      assert Consumer.queue_group_for(subject) == "llm_workers",
             "#{subject} must be shared: two instances answering it double the side effect"
    end
  end

  test "every queued subject is actually subscribed" do
    subscribed = Consumer.subscription_subjects()

    for subject <- Consumer.queued_subjects() do
      assert subject in subscribed,
             "#{subject} is queued but not subscribed, so the queue group protects nothing"
    end
  end

  test "request/reply services are left on a plain subscription" do
    # A caller keeps the first reply, and queueing these would route the work to
    # whichever instance happens to be connected rather than the one holding the
    # model.
    for subject <- ["llm.request.chat", "llm.usage.query", "llm.metrics.get", "llm.embed.request"] do
      assert Consumer.queue_group_for(subject) == nil
    end
  end

  test "an unknown subject gets no queue group" do
    assert Consumer.queue_group_for("something.nobody.handles") == nil
  end
end
