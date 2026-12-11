defmodule BotArmyLlm.ChatPromptTest do
  @moduledoc """
  A chat request with no prompt must be refused, not answered.

  Measured 2026-12-11 against llm_proxy 0.17.7 on the laptop: a bare
  `{"request_id": …}` on `pi-go.llm.request.chat.interactive` came back in 1.4 s with
  `provider: ollama`, `model_used: gemma4:31b-cloud`, `tokens: {input: 0, output: 0}` and a
  confident paragraph about an image nobody sent. The prompt had been dropped (only
  `prompt_context.prompt` was read), the model free-associated, and the door replied with
  `content` and no error — so `make llm-lane-smoke`, which only asked whether a responder
  replied, was green the whole time.

  These tests pin the decision as a pure function so they run with no broker and no model.
  """
  use ExUnit.Case
  @moduletag :client

  alias BotArmyLlm.NATS.Consumer

  describe "prompt_for_chat/1" do
    test "reads the documented legacy shape pi-go sends" do
      assert Consumer.prompt_for_chat(%{"prompt_context" => %{"prompt" => "hello"}}) ==
               {:ok, "hello"}
    end

    test "reads the Anthropic-style messages shape" do
      assert Consumer.prompt_for_chat(%{
               "system" => "be brief",
               "messages" => [%{"role" => "user", "content" => "hello"}]
             }) == {:ok, "hello"}
    end

    test "reads a top-level prompt, because that is what a caller reaches for first" do
      assert Consumer.prompt_for_chat(%{"request_id" => "rid-1", "prompt" => "hello"}) ==
               {:ok, "hello"}
    end

    test "prefers the documented shape over the tolerant one" do
      assert Consumer.prompt_for_chat(%{
               "prompt_context" => %{"prompt" => "documented"},
               "prompt" => "fallback"
             }) == {:ok, "documented"}
    end

    test "a request that names no prompt is :missing, not an empty prompt" do
      assert Consumer.prompt_for_chat(%{"request_id" => "rid-1"}) == :missing
      assert Consumer.prompt_for_chat(%{}) == :missing
      assert Consumer.prompt_for_chat(nil) == :missing
    end

    test "blank text is not a prompt" do
      assert Consumer.prompt_for_chat(%{"prompt" => "   \n "}) == :missing
      assert Consumer.prompt_for_chat(%{"prompt_context" => %{"prompt" => ""}}) == :missing
    end

    test "an empty messages list is not a prompt" do
      assert Consumer.prompt_for_chat(%{"system" => "be brief", "messages" => []}) == :missing
    end

    test "the refusal names the fields the request should have carried" do
      reply = Consumer.missing_prompt_reply(%{"request_id" => "rid-1"})

      assert reply["ok"] == false
      assert reply["error"] == "missing_prompt"
      assert reply["code"] == "validation_error"
      assert reply["request_id"] == "rid-1"
      assert reply["expected"] =~ "prompt_context.prompt"
      refute Map.has_key?(reply, "content")
    end

    test "a malformed prompt_context is not a crash" do
      assert Consumer.prompt_for_chat(%{"prompt_context" => "hello"}) == :missing
      assert Consumer.prompt_for_chat(%{"prompt_context" => nil}) == :missing
    end
  end
end
