defmodule BotArmyLlm.RerankConfig do
  @moduledoc """
  Where retrieval's second stage lives, and how much of it to ask for.

  Embedding answers "which documents are near this query"; a reranker answers "does
  this document answer it". The fleet's embedder has been the Steam Deck since
  2026-12-16, and the same machine serves `bge-reranker-v2-m3` on `:8093`
  (`salt/deck/llama_rerank.sls`), so this module is the read side of that state:
  four keys, one URL, no pool.

  No pool on purpose. A reranker's candidates come from one query and the whole
  ordering must come from one model — two hosts with different quantizations would
  return two different orders for the same pair, and a caller that fell through to
  the second host mid-request would get a ranking that is neither host's. When the
  Deck is asleep, reranking is skipped and the vector order stands (see
  `BotArmyLlm.Handlers.RAGHandler`), which degrades to what the fleet did before
  this existed rather than to something worse.

  Disabled by default: an empty `BOT_ARMY_LLM_RERANK_URL` means search returns
  cosine order, so a host that is not configured can never be mistaken for a host
  that is down.
  """

  alias BotArmyLlm.Config

  @doc """
  Base URL of a `llama-server --reranking` host, or `nil` when reranking is off.
  """
  def rerank_url do
    case Config.get("BOT_ARMY_LLM_RERANK_URL") do
      nil -> nil
      raw -> normalise_url(raw)
    end
  end

  @doc "True when a reranker host is configured."
  def rerank_enabled?, do: rerank_url() != nil

  @doc """
  HTTP timeout (ms) for one rerank request.

  15000 is deliberately not the embedding timeout: one rerank call is many decodes
  (one per candidate, because `-np 1` on the host gives the whole context to the
  single pair in flight), so 20 candidates of 300 tokens is a second of Deck time
  against 17/s embeddings. A timeout that fires mid-rerank costs the caller the
  whole ordering, so it is generous on purpose.
  """
  def rerank_timeout_ms do
    parse_timeout_ms(Config.get("BOT_ARMY_LLM_RERANK_TIMEOUT_MS"), 15_000)
  end

  @doc """
  Connect timeout (ms) for the rerank host.

  Same reasoning as the embedding pool's: a slept Steam Deck keeps its Tailscale
  name, so the SYN hangs and the cost of "it is not there" is the connect timeout.
  Skipping the rerank must be cheaper than waiting for one.
  """
  def rerank_connect_timeout_ms do
    parse_timeout_ms(Config.get("BOT_ARMY_LLM_RERANK_CONNECT_TIMEOUT_MS"), 1_500)
  end

  @doc """
  How many candidates to fetch per result wanted before reranking.

  A reranker can only reorder what it is shown: if the passage that answers the
  question came back from the vector store at rank 14 and the caller asked for 5,
  fetching 5 makes the reranker a no-op with extra latency. Four is the usual
  over-fetch for a cross-encoder and is what the fleet measured as affordable
  (20 candidates ≈ 1 s on the Deck).
  """
  def candidate_factor do
    case Config.get("BOT_ARMY_LLM_RERANK_CANDIDATE_FACTOR") do
      nil -> 4
      raw -> parse_positive_int(raw, 4)
    end
  end

  @doc """
  Candidate count for `limit` results: `limit * candidate_factor`, floored at 10
  and capped at 50.

  The floor makes small limits useful (limit 1 still gets a choice of 10), and the
  cap is what keeps a caller asking for 50 results from turning one search into
  200 sequential decodes on a handheld.
  """
  def candidate_count(limit) when is_integer(limit) and limit > 0 do
    limit
    |> Kernel.*(candidate_factor())
    |> max(10)
    |> min(50)
  end

  def candidate_count(limit), do: candidate_count(parse_positive_int(limit, 5))

  defp normalise_url(raw) when is_binary(raw) do
    case raw |> String.trim() |> String.trim_trailing("/") do
      "" -> nil
      url -> url
    end
  end

  defp normalise_url(_), do: nil

  defp parse_timeout_ms(nil, default), do: default

  defp parse_timeout_ms(raw, default) when is_binary(raw) do
    case Integer.parse(String.trim(raw)) do
      {ms, _} when ms > 0 -> ms
      _ -> default
    end
  end

  defp parse_timeout_ms(raw, _default) when is_integer(raw) and raw > 0, do: raw
  defp parse_timeout_ms(_, default), do: default

  defp parse_positive_int(raw, default) when is_binary(raw) do
    case Integer.parse(String.trim(raw)) do
      {n, _} when n > 0 -> n
      _ -> default
    end
  end

  defp parse_positive_int(raw, _default) when is_integer(raw) and raw > 0, do: raw
  defp parse_positive_int(_, default), do: default
end
