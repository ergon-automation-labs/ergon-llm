defmodule BotArmyLlm.OllamaUsage do
  @moduledoc """
  Turns an Ollama chat response body into the completion **and** the token counts the daemon
  reported.

  Ollama measures the prompt and generation itself and puts the numbers in the response. The
  bot parsed the body for `message.content` only, so every local call recorded
  `tokens_input: 0, tokens_output: 0` while the real counts were in the same JSON
  (`prompt_eval_count: 23, eval_count: 1` measured on mini, 2026-12-11). The counts matter:
  `prompt_eval_count` is what the model actually evaluated after its chat template, which is
  the number a context budget wants, not a tokenizer guess made on our side.

  Two dialects, one shape:

    * native `/api/chat` -- `prompt_eval_count` / `eval_count`
    * OpenAI-compatible `/v1/chat/completions` -- `usage.prompt_tokens` / `usage.completion_tokens`

  A missing or nonsensical count becomes `0`, never `nil`: a report that adds up `nil` raises,
  and a count nobody measured is 0 only if we say so here, once.
  """

  @type usage :: %{
          completion: String.t(),
          tokens_input: non_neg_integer(),
          tokens_output: non_neg_integer()
        }

  @doc """
  Reads a response body (or an already-decoded map) in `dialect` (`:native` or `:openai`).

  Returns `{:error, :invalid_response_format}` when the body is not JSON or carries no
  `message.content` string -- the same verdict the call sites used to compute themselves.
  """
  @spec response(binary | map, :native | :openai) ::
          {:ok, usage} | {:error, :invalid_response_format}
  def response(body, dialect) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} when is_map(decoded) -> response(decoded, dialect)
      _ -> {:error, :invalid_response_format}
    end
  end

  def response(decoded, :native) when is_map(decoded) do
    build(
      get_in(decoded, ["message", "content"]),
      decoded["prompt_eval_count"],
      decoded["eval_count"]
    )
  end

  def response(decoded, :openai) when is_map(decoded) do
    usage = decoded["usage"] || %{}

    build(
      get_in(decoded, ["choices", Access.at(0), "message", "content"]),
      usage["prompt_tokens"],
      usage["completion_tokens"]
    )
  end

  def response(_body, _dialect), do: {:error, :invalid_response_format}

  defp build(completion, input, output) when is_binary(completion) do
    {:ok,
     %{
       completion: completion,
       tokens_input: count(input),
       tokens_output: count(output)
     }}
  end

  defp build(_completion, _input, _output), do: {:error, :invalid_response_format}

  defp count(value) when is_integer(value) and value >= 0, do: value
  defp count(value) when is_float(value) and value >= 0, do: trunc(value)
  defp count(_value), do: 0
end
