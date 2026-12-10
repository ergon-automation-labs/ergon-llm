defmodule BotArmyLlm.NATS.PublisherSubjectTest do
  use ExUnit.Case, async: true
  @moduletag :unit

  alias BotArmyLlm.NATS.Publisher

  test "a domain-scoped completion reaches the subject its requester subscribed to" do
    for event <- ~w(
          llm.completion.terrain.story_generation
          llm.completion.terrain.lesson_generation
          llm.completion.terrain.game_generation
          llm.completion.spots.spots
        ) do
      assert Publisher.subject_for(event) == "events." <> event
    end
  end

  test "known events keep their subjects" do
    assert Publisher.subject_for("llm.completion") == "events.llm.completion"
    assert Publisher.subject_for("llm.error") == "events.llm.error"
  end

  test "anything else is still unknown" do
    for event <- [
          "llm.completion.terrain",
          "llm.completion.terrain.story.extra",
          "llm.completion.Terrain.story",
          "llm.completion.terrain.>",
          "llm.made.up",
          "gtd.task.created",
          nil
        ] do
      assert Publisher.subject_for(event) == "events.llm.unknown"
    end
  end
end
