defmodule BotArmyLlm.OllamaUsageTest do
  use ExUnit.Case, async: true

  alias BotArmyLlm.OllamaUsage

  # Both bodies are shapes ollama actually returns (the native one is copied from a live
  # response on mini, 2026-12-11: prompt_eval_count 23, eval_count 1).
  @native_body ~s({"model":"qwen4:35b-a3b-q4_K_M","created_at":"2026-12-11T16:00:00Z",
"message":{"role":"assistant","content":"Hello"},"done":true,"done_reason":"stop",
"total_duration":9027471542,"prompt_eval_count":23,"eval_count":1})

  @openai_body ~s({"model":"qwen4:35b-a3b-q4_K_M",
"choices":[{"index":0,"message":{"role":"assistant","content":"Hello"},"finish_reason":"stop"}],
"usage":{"prompt_tokens":23,"completion_tokens":1,"total_tokens":24}})

  describe "native /api/chat" do
    test "reports the counts the daemon measured" do
      assert {:ok, answer} = OllamaUsage.response(@native_body, :native)
      assert answer.completion == "Hello"
      assert answer.tokens_input == 23
      assert answer.tokens_output == 1
    end

    test "an empty completion is still a response" do
      body =
        ~s({"message":{"role":"assistant","content":""},"prompt_eval_count":5,"eval_count":0})

      assert {:ok, answer} = OllamaUsage.response(body, :native)
      assert answer.completion == ""
      assert answer.tokens_input == 5
      assert answer.tokens_output == 0
    end

    test "a body without counts is zero tokens, not a missing key" do
      body = ~s({"message":{"role":"assistant","content":"hi"}})

      assert {:ok, answer} = OllamaUsage.response(body, :native)
      assert answer.tokens_input == 0
      assert answer.tokens_output == 0
    end

    test "nonsense counts are 0, because a report that sums nil raises" do
      body = ~s({"message":{"content":"hi"},"prompt_eval_count":"many","eval_count":-4})

      assert {:ok, answer} = OllamaUsage.response(body, :native)
      assert answer.tokens_input == 0
      assert answer.tokens_output == 0
    end

    test "a float count is truncated rather than dropped" do
      body = ~s({"message":{"content":"hi"},"prompt_eval_count":23.0,"eval_count":1.6})

      assert {:ok, answer} = OllamaUsage.response(body, :native)
      assert answer.tokens_input == 23
      assert answer.tokens_output == 1
    end
  end

  describe "OpenAI-compatible /v1/chat/completions" do
    test "reads usage.prompt_tokens / usage.completion_tokens" do
      assert {:ok, answer} = OllamaUsage.response(@openai_body, :openai)
      assert answer.completion == "Hello"
      assert answer.tokens_input == 23
      assert answer.tokens_output == 1
    end

    test "a missing usage block is zero tokens" do
      body = ~s({"choices":[{"message":{"content":"hi"}}]})

      assert {:ok, answer} = OllamaUsage.response(body, :openai)
      assert answer.tokens_input == 0
      assert answer.tokens_output == 0
    end

    test "a native body read as OpenAI is a shape error, not an empty answer" do
      assert {:error, :invalid_response_format} = OllamaUsage.response(@native_body, :openai)
    end
  end

  describe "rejections" do
    test "non-JSON is a shape error" do
      assert {:error, :invalid_response_format} =
               OllamaUsage.response("<html>502</html>", :native)
    end

    test "JSON without a content string is a shape error" do
      assert {:error, :invalid_response_format} =
               OllamaUsage.response(~s({"message":{"role":"assistant"}}), :native)

      assert {:error, :invalid_response_format} =
               OllamaUsage.response(~s({"message":{"content":null}}), :native)

      assert {:error, :invalid_response_format} = OllamaUsage.response(~s([1,2,3]), :native)
    end

    test "an unknown dialect is a shape error" do
      assert {:error, :invalid_response_format} = OllamaUsage.response(@native_body, :anthropic)
    end
  end
end
