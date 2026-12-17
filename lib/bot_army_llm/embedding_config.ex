defmodule BotArmyLlm.EmbeddingConfig do
  @moduledoc """
  Runtime embedding settings for RAG (`llm.rag.*`), `llm.embed.request`, and `LlmClient.embed/2`.

  Configured via environment variables (see `bot_army_infra/salt/bots/llm_bot.sls` and
  `pillar/air-secrets.sls` `llm.embed`):

  | Setting | Role |
  |---------|------|
  | `BOT_ARMY_LLM_EMBED_DEFAULT_MODEL` | Ollama `/api/embed` model when the caller omits `model`. |
  | `BOT_ARMY_LLM_OPENROUTER_EMBED_DEFAULT_MODEL` | OpenRouter embeddings model when the caller omits `model`. If unset or empty, falls back to `default_model/0` (same id as Ollama). |
  | `BOT_ARMY_LLM_HANDHELD_EMBED_URL` | One or more handheld `llama-server --embedding` base URLs, comma separated, in preference order. |
  | `BOT_ARMY_LLM_HANDHELD_ROUTING` | `rotate` (default) or `failover`. Rotate spreads requests across the hosts; failover always starts at the first. Both fall through the rest on error. |
  | `BOT_ARMY_LLM_HANDHELD_EMBED_TIMEOUT_MS` | Response timeout for a handheld request. |
  | `BOT_ARMY_LLM_HANDHELD_CONNECT_TIMEOUT_MS` | Connect timeout per handheld host (default 1500 ms). This is what a sleeping host costs before the next one is tried. |
  | `OLLAMA_EMBED_TIMEOUT_MS` | HTTP recv timeout for Ollama `/api/embed`. |
  | `OPENROUTER_EMBEDDINGS_URL` | Full URL for OpenRouter embeddings POST. |
  | `OPENROUTER_EMBED_TIMEOUT_MS` | HTTP timeout for OpenRouter embeddings. |
  | `llm.embed.openrouter` / `ollama` + `embed_ipm` / `embed_opm` (pillar) | Optional; Salt adds OpenRouter and/or Ollama rows to `llm_pricing.json`. Flat fallbacks: `embed_openrouter_ipm` / `embed_openrouter_opm`, `embed_ollama_ipm` / `embed_ollama_opm` (see `llm_bot.sls`). |
  """

  @default_model "nomic-embed-text"
  @default_openrouter_embeddings_url "https://openrouter.ai/api/v1/embeddings"

  @doc "Default Ollama embedding model when NATS payload or `LlmClient.embed/2` omits `model`."
  def default_model do
    BotArmyLlm.Config.get("BOT_ARMY_LLM_EMBED_DEFAULT_MODEL") || @default_model
  end

  @doc """
  OpenRouter embedding model when the caller omits `model`.

  Set `BOT_ARMY_LLM_OPENROUTER_EMBED_DEFAULT_MODEL` to a different slug than Ollama (e.g. OpenAI
  embeddings on OpenRouter). If unset, uses `default_model/0` so both providers tried the same id.
  """
  def openrouter_embed_default_model do
    case BotArmyLlm.Config.get("BOT_ARMY_LLM_OPENROUTER_EMBED_DEFAULT_MODEL") do
      nil -> default_model()
      "" -> default_model()
      m when is_binary(m) -> m
    end
  end

  @doc """
  Normalizes NATS `model` field: `nil` or blank → `nil` (use per-provider defaults in `LlmClient.embed/2`);
  otherwise the same model id is sent to Ollama and OpenRouter.
  """
  def optional_explicit_model(nil), do: nil
  def optional_explicit_model(""), do: nil
  def optional_explicit_model(m) when is_binary(m), do: m

  @doc "HTTP timeout (ms) for Ollama `POST .../api/embed`."
  def ollama_embed_timeout_ms do
    parse_timeout_ms(BotArmyLlm.Config.get("OLLAMA_EMBED_TIMEOUT_MS"), 120_000)
  end

  @doc "Full URL for OpenRouter-compatible embeddings API."
  def openrouter_embeddings_url do
    BotArmyLlm.Config.get("OPENROUTER_EMBEDDINGS_URL") || @default_openrouter_embeddings_url
  end

  @doc "HTTP timeout (ms) for OpenRouter embeddings request."
  def openrouter_embed_timeout_ms do
    parse_timeout_ms(BotArmyLlm.Config.get("OPENROUTER_EMBED_TIMEOUT_MS"), 30_000)
  end

  @doc """
  Base URLs of handheld `llama-server --embedding` hosts (OpenAI-compatible
  `/v1/embeddings`), in preference order, e.g.
  `http://100.73.149.104:8091,http://100.105.21.32:8092`.

  A comma-separated value is a **pool**, not a mistake, and the order is the
  preference: the Steam Deck first because it embeds at ~17/s, the Retroid Pocket
  Nova second at ~5/s. Both serve the same `nomic-embed-text` F16 model, so a
  vector from either host has the same 768 dimensions — a caller cannot tell them
  apart, which is the whole reason a spare can be pooled at all.

  Empty list means the handheld provider is unavailable.
  """
  def handheld_embed_urls do
    case BotArmyLlm.Config.get("BOT_ARMY_LLM_HANDHELD_EMBED_URL") do
      nil ->
        []

      raw ->
        raw
        |> String.split(",")
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == ""))
        |> Enum.map(&String.trim_trailing(&1, "/"))
    end
  end

  @doc """
  The first handheld URL, or nil. Kept for callers and logs that speak of "the"
  handheld; `handheld_embed_urls/0` is the whole pool.
  """
  def handheld_embed_url do
    case handheld_embed_urls() do
      [] -> nil
      [url | _] -> url
    end
  end

  @doc """
  Connect timeout (ms) for one handheld host.

  This is the cost of a host that is not there. A Steam Deck that went to sleep
  still has a Tailscale address; the SYN is what hangs, and the fleet measured the
  whole 5000 ms handheld timeout being spent on `:connect_timeout`. With a pool, a
  dead host must cost the *connect* timeout and nothing more, so that is a separate
  number from the response timeout: 1500 ms is 2.5x the worst measured handheld
  round trip (0.62 s at p95 with five in flight) and short enough that falling
  through to the next host stays under the caller's own timeout.
  """
  def handheld_connect_timeout_ms do
    parse_timeout_ms(BotArmyLlm.Config.get("BOT_ARMY_LLM_HANDHELD_CONNECT_TIMEOUT_MS"), 1_500)
  end

  @doc """
  How requests are spread over `handheld_embed_urls/0`.

  * `:rotate` (default) — start at the next host in turn, so a spare host's
    capacity is actually used rather than standing by.
  * `:failover` — always start at the first host and only move on when it fails.
    Right when the second host is much slower and only wanted during an outage.

  Both fall through the remaining hosts on error, so neither turns a single dead
  host into a failed embedding.
  """
  def handheld_routing do
    case BotArmyLlm.Config.get("BOT_ARMY_LLM_HANDHELD_ROUTING") do
      v when is_binary(v) ->
        case String.downcase(String.trim(v)) do
          "failover" -> :failover
          _ -> :rotate
        end

      _ ->
        :rotate
    end
  end

  @doc "HTTP timeout (ms) for a handheld embeddings request."
  def handheld_embed_timeout_ms do
    parse_timeout_ms(BotArmyLlm.Config.get("BOT_ARMY_LLM_HANDHELD_EMBED_TIMEOUT_MS"), 60_000)
  end

  defp parse_timeout_ms(nil, default), do: default

  defp parse_timeout_ms(value, default) do
    case Integer.parse(value) do
      {parsed, ""} when parsed > 0 -> parsed
      _ -> default
    end
  end
end
