defmodule BotArmyLlm.LlmClient do
  @moduledoc """
  Multi-provider LLM client with complexity-aware routing.

  ## Routing flow

  1. Score prompt complexity: :light | :medium | :heavy (heuristic, no LLM call)
  2. Select provider chain based on complexity:
     - :light/:medium  → local Ollama → blackbox.ai → openrouter → anthropic
     - :heavy          → blackbox.ai → openrouter → anthropic (skip local)
  3. Local Ollama routing uses OllamaHealthChecker to pick the lowest-latency
     healthy node (Air now, Mini when it comes online).
  4. Fall through the chain on any failure.

  ## Model tiers (configured via env vars, set by Salt from pillar)

  Each provider has light/medium/heavy model variants:
    OLLAMA_MODEL_LIGHT / OLLAMA_MODEL_MEDIUM
    BLACKBOX_MODEL_LIGHT / BLACKBOX_MODEL_MEDIUM / BLACKBOX_MODEL_HEAVY
    OPENROUTER_MODEL_LIGHT / OPENROUTER_MODEL_MEDIUM / OPENROUTER_MODEL_HEAVY
    ANTHROPIC_MODEL_LIGHT / ANTHROPIC_MODEL_MEDIUM / ANTHROPIC_MODEL_HEAVY

  ## Return value

  {:ok, %{completion: str, model_used: str, provider: atom,
          tokens_input: int, tokens_output: int, latency_ms: int}}
  | {:error, reason}
  """

  require Logger

  alias BotArmyLlm.{
    ComplexityScorer,
    EmbeddingConfig,
    HttpFallback,
    OllamaHealthChecker,
    OllamaWireFormat,
    RerankConfig,
    RoutingEngine,
    SafetyClassifier
  }

  # Get health checker module from app config (for testing) or use default
  defp health_checker_module do
    Application.get_env(:bot_army_llm, :ollama_health_checker, OllamaHealthChecker)
  end

  @doc """
  Whether a local node can take more work right now.

  Public because a *caller* can need it: a local-only request (an uncensored one)
  has no cloud fallback by design — that is what makes it uncensored — so while
  local nodes are loaded it waits, and a job that waits looks hung to whoever is
  watching `llm.job.status`. Asking here lets the waiting be announced.

  Answers `true` ("nothing to warn about") when the health checker cannot answer
  at all: an absent opinion is not a reason to log a warning about load.
  """
  @spec local_load_acceptable?() :: boolean()
  def local_load_acceptable? do
    health_checker_module().load_acceptable?()
  rescue
    _error -> true
  catch
    _kind, _reason -> true
  end

  # Per-request node targeting. Callers (and test doubles) that predate node
  # pinning implement only best_ollama_node/1, so route to /2 only when a node
  # was actually named.
  defp best_ollama_node_for(complexity, opts) do
    case requested_node(opts) do
      nil -> health_checker_module().best_ollama_node(complexity)
      node -> health_checker_module().best_ollama_node(complexity, node)
    end
  end

  defp requested_node(opts) do
    case Keyword.get(opts, :ollama_node) do
      value when is_binary(value) ->
        case String.trim(value) do
          "" -> nil
          "auto" -> nil
          other -> other
        end

      value when is_atom(value) and not is_nil(value) ->
        Atom.to_string(value)

      _other ->
        nil
    end
  end

  # A named type wins over the scored complexity. An unparseable type is not a
  # request for uncensored anything — it is a typo — so it scores as usual and
  # says so, rather than becoming a silent routing change.
  defp request_complexity(scored, opts) do
    case Keyword.get(opts, :model_type) do
      nil ->
        scored

      requested ->
        case BotArmyLlm.ModelType.parse(requested) do
          {:ok, type} ->
            type

          :error ->
            Logger.warning(
              "LLM: unknown model_type #{inspect(requested)} — ignoring it and scoring the prompt as #{scored}"
            )

            scored
        end
    end
  end

  defp anthropic_url,
    do:
      BotArmyLibraryRuntime.ConfigLoader.get(
        "ANTHROPIC_BASE_URL",
        "https://api.anthropic.com/v1/messages"
      )

  defp anthropic_fallback_url,
    do:
      BotArmyLibraryRuntime.ConfigLoader.get(
        "ANTHROPIC_FALLBACK_URL",
        "https://api.anthropic.com/v1/messages"
      )

  defp openrouter_fallback_url,
    do:
      BotArmyLibraryRuntime.ConfigLoader.get(
        "OPENROUTER_FALLBACK_URL",
        "https://openrouter.ai/api/v1/chat/completions"
      )

  @doc """
  Complete a prompt using the best available provider.

  Checks payload for sensitive data (API keys, credentials, PII, etc.)
  and routes to local-only providers if sensitive content detected.

  Options:
    - `model`: Override model selection ("auto" uses complexity routing)
    - `model_type`: Ask for a type by name — `:light | :medium | :heavy |
      :uncensored`, or the same as a string (see `BotArmyLlm.ModelType`).
      `:uncensored` replaces the scored complexity: the type is a promise about
      who may answer, not a difficulty.
    - `temperature`: Generation temperature (default: 0.7)
    - `max_tokens`: Max response tokens (default: 1000)
  """
  def complete(text, opts \\ []) when is_binary(text) do
    text = BotArmyLlm.ReasoningScaffold.wrap(text, opts)
    start_time = System.monotonic_time(:millisecond)
    complexity = request_complexity(ComplexityScorer.score(text), opts)
    allow_cloud_when_sensitive = Keyword.get(opts, :allow_cloud_when_sensitive, false)

    # Determine the routed model based on complexity
    capability =
      case complexity do
        :heavy -> "high-reasoning"
        :medium -> "general"
        :uncensored -> "general"
        :light -> "fast_cheap"
      end

    {routed_model, _source} = RoutingEngine.route(capability, Keyword.get(opts, :model))

    # Check for sensitive data before routing
    providers = chain_for(text, complexity, opts, allow_cloud_when_sensitive)

    Logger.debug(
      "LLM routing: complexity=#{complexity}, routed_model=#{routed_model}, chain=#{inspect(providers)}, safety_checked=true"
    )

    case try_providers(providers, text, complexity, opts) do
      {:ok, result} ->
        latency = System.monotonic_time(:millisecond) - start_time
        # Ensure we use the routed model if no specific model was returned by the provider
        final_result = Map.put(result, :model_used, result.model_used || routed_model)
        {:ok, Map.put(final_result, :latency_ms, latency)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Whether any provider in this request's chain could serve it *here and now*.

  Two `llm_proxy` nodes subscribe to every chat subject with no queue group, so whichever
  answers first speaks for the fleet. A node whose local Ollama is unusable and whose cloud
  breakers are open cannot serve, but it can still win that race — it fails in ~40 ms, and on
  2026-12-16 `mini` answered every request `{:degraded_provider, ":no_providers_available"}`
  ahead of `air`'s working proxy. Callers use this to stay silent instead, so that the node
  that *can* serve is the one that answers.

  The chain is built by `chain_for/4` — the same function `complete/2` routes through — so a
  provider pinned by `provider:`, `source:` or `:uncensored` is judged by its own rules and a
  pin that cannot be honoured here is not reachable rather than silently rerouted.

  Deliberately one-sided: **a wrong `false` silences a working proxy, a wrong `true` only
  means "serve as before"**. So a chain step that cannot be judged (a health checker that is
  not running, a breaker that cannot be asked) counts as reachable, and the whole check
  answers `true` rather than raising.
  """
  @spec reachable?(String.t(), keyword()) :: boolean()
  def reachable?(text, opts \\ []) when is_binary(text) do
    text = BotArmyLlm.ReasoningScaffold.wrap(text, opts)
    complexity = request_complexity(ComplexityScorer.score(text), opts)
    allow_cloud_when_sensitive = Keyword.get(opts, :allow_cloud_when_sensitive, false)

    case chain_for(text, complexity, opts, allow_cloud_when_sensitive) do
      {:error, _refused} ->
        false

      providers when is_list(providers) ->
        Enum.any?(providers, &reachable_provider?(&1, complexity, opts))
    end
  catch
    # "I cannot tell whether I can serve" is not the claim "I cannot serve". The first must not
    # silence a proxy that would have answered.
    _kind, _reason -> true
  end

  defp reachable_provider?(provider, complexity, opts) do
    key = breaker_key(provider, complexity, opts)

    BotArmyLlm.CircuitBreaker.allow?(key) == :ok and
      provider_answers_here?(provider, complexity, opts)
  end

  # A cloud provider is reachable when its circuit breaker would let it try. Its liveness is a
  # remote fact, and the breaker is exactly the local memory of it.
  defp provider_answers_here?(provider, _complexity, _opts)
       when provider not in [:ollama, :local_ollama],
       do: true

  # Local Ollama is the one step whose answer is a local fact: which node would take the work.
  # The breaker does not know a node is unplugged, and `complete/2` finds out by asking
  # `best_ollama_node/1,2` — so does this, about the same nodes the turn would ask about.
  #
  # `local_ollama` is resolved from its allowlist first, because that is where a model's node
  # comes from (`local_ollama_target/1`): asking the implicit question, "is any node healthy",
  # answers for a turn that will never ask it. Measured 2026-12-20 22:51: mini's proxy passed
  # the gate on its own loopback being healthy and then failed the pinned model's node with
  # `{:ollama_unavailable, {:node_not_configured, "mini"}}` — its `OLLAMA_MINI_URL` is blank by
  # design — so spots got `:no_providers_available` while air's proxy was serving the same
  # request by proxying to mini.
  defp provider_answers_here?(:local_ollama, complexity, opts) do
    case BotArmyLlm.LocalOllama.resolve(opts) do
      {:ok, resolved} ->
        resolved
        |> candidate_nodes()
        |> first_usable_answer(complexity, opts)

      # A model the allowlist does not know, or an allowlist that is empty, is a caller error
      # every proxy agrees on — and the caller learns the allowed names from the error. Only a
      # node this machine cannot reach is another machine's job.
      {:error, {:model_not_allowed, _, _}} ->
        true

      {:error, {:model_not_configured, :local_ollama}} ->
        true
    end
  end

  # The default `ollama` provider also honours a tier's node list when it has one.
  defp provider_answers_here?(_provider, complexity, opts) do
    case Keyword.get(opts, :ollama_nodes) do
      [_ | _] = nodes -> first_usable_answer(nodes, complexity, opts)
      _ -> ask_node(Keyword.get(opts, :ollama_node), complexity, opts) |> answered?()
    end
  end

  defp first_usable_answer(nodes, complexity, opts) do
    nodes
    |> BotArmyLlm.LocalOllama.first_usable(fn node -> ask_node(node, complexity, opts) end)
    |> answered?()
  end

  defp ask_node(node, complexity, _opts) when is_binary(node) and node != "" do
    health_checker_module().best_ollama_node(complexity, node)
  end

  defp ask_node(_node, complexity, _opts),
    do: health_checker_module().best_ollama_node(complexity)

  # "Nobody answered the question" is not the answer "no node can serve". A checker that is
  # absent, busy or wedged belongs on the reachable side, where the only cost is answering
  # as before.
  defp answered?({:ok, _url_model}), do: true

  defp answered?({:error, reason})
       when reason in [:health_checker_not_running, :health_checker_busy],
       do: true

  defp answered?(_other), do: false

  @doc """
  Generate embeddings for a text string using OpenAI-compatible or Ollama API.

  When `model` is `nil`, Ollama uses `EmbeddingConfig.default_model/0` and OpenRouter uses
  `EmbeddingConfig.openrouter_embed_default_model/0` (can differ). When `model` is a binary, both
  providers receive that id.

  Checks payload for sensitive data (API keys, credentials, PII, etc.)
  and routes to local-only providers if sensitive content detected.

  Returns: `{:ok, %{embedding: [float], model_used: str, latency_ms: int}}`
  """
  def embed(text, model \\ nil) when is_binary(text) and (is_binary(model) or is_nil(model)) do
    {ollama_model, openrouter_model} =
      case model do
        nil ->
          {EmbeddingConfig.default_model(), EmbeddingConfig.openrouter_embed_default_model()}

        m when is_binary(m) ->
          {m, m}
      end

    start_time = System.monotonic_time(:millisecond)

    # Check for sensitive data before routing
    chain = resolved_embed_provider_chain()

    providers =
      if SafetyClassifier.safe_for_cloud?(text) do
        chain
      else
        SafetyClassifier.log_decision(
          :contains_sensitive,
          "routing embed to local-only providers"
        )

        # Local only - keep the local providers (our own Ollama and handheld hosts)
        Enum.filter(chain, fn p -> p in [:ollama_embed, :handheld_embed] end)
      end

    Logger.debug("Embed routing: providers=#{inspect(providers)}, safety_checked=true")

    case try_embed_providers(providers, text, ollama_model, openrouter_model) do
      {:ok, result} ->
        latency = System.monotonic_time(:millisecond) - start_time
        {:ok, Map.put(result, :latency_ms, latency)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Rank `documents` (plain strings) against `query` with the handheld reranker.

  Retrieval's second stage. The vector store orders by cosine distance, which
  answers "near this query" and not "answers this question"; a cross-encoder reads
  the pair together and scores relevance directly. The host serves
  `bge-reranker-v2-m3` on the Steam Deck (`llama-server --reranking`).

  Returns `{:ok, [%{index: i, score: s}]}` sorted best-first, where `index` is the
  position in `documents` — the caller keeps its own list and applies the order.

  Sorted here even though the host sorts too: the contract a caller relies on is
  this function's, and a host that changed its reply order (TEI's `/rerank` returns
  a bare array; the OAI shape nests it under `results`) must not silently reorder
  the fleet's search results.

  Options:
    - `:model` — the id sent to the host (default `"bge-reranker"`, which is
      cosmetic: a llama.cpp server serves the one model it was started with)

  Returns `{:error, :rerank_not_configured}` when no host is configured, so a
  caller can distinguish "off" from "down" and degrade to vector order.
  """
  def rerank(query, documents, opts \\ [])
      when is_binary(query) and is_list(documents) and is_list(opts) do
    cond do
      Enum.any?(documents, &(not is_binary(&1))) ->
        {:error, :invalid_documents}

      documents == [] ->
        {:ok, []}

      true ->
        case RerankConfig.rerank_url() do
          nil -> {:error, :rerank_not_configured}
          url -> handheld_rerank_call(url, query, documents, opts)
        end
    end
  end

  @doc """
  Complete using a pre-built messages list (for multi-turn conversations).

  Takes a messages list with format: [%{"role" => "user|assistant", "content" => text}, ...]
  Checks all message content for sensitive data and routes to local-only if found.

  Options:
    - `model`: Override model selection ("auto" uses complexity routing)
    - `model_type`: Ask for a type by name (see `complete/2`)
    - `temperature`: Generation temperature (default: 0.7)
    - `max_tokens`: Max response tokens (default: 1000)
  """
  def complete_messages(messages, opts \\ []) when is_list(messages) do
    messages = BotArmyLlm.ReasoningScaffold.wrap_messages(messages, opts)
    start_time = System.monotonic_time(:millisecond)

    # Score based on the last user message if available
    scored =
      messages
      |> Enum.reverse()
      |> Enum.find(&(&1["role"] == "user"))
      |> case do
        %{"content" => content} when is_binary(content) -> ComplexityScorer.score(content)
        _ -> :medium
      end

    complexity = request_complexity(scored, opts)

    # Determine the routed model based on complexity
    capability =
      case complexity do
        :heavy -> "high-reasoning"
        :medium -> "general"
        :uncensored -> "general"
        :light -> "fast_cheap"
      end

    {routed_model, _source} = RoutingEngine.route(capability, Keyword.get(opts, :model))

    # Check all messages for sensitive data
    messages_text = Enum.map_join(messages, " ", & &1["content"])

    providers =
      if SafetyClassifier.safe_for_cloud?(messages_text) do
        provider_chain(complexity)
      else
        SafetyClassifier.log_decision(
          :contains_sensitive,
          "routing to local-only providers (multi-turn)"
        )

        # Local only
        [:ollama]
      end
      |> apply_source(opts)
      |> drop_failed_providers(opts)

    Logger.debug(
      "LLM routing (messages): complexity=#{complexity}, routed_model=#{routed_model}, chain=#{inspect(providers)}, safety_checked=true"
    )

    case try_providers_messages(providers, messages, complexity, opts) do
      {:ok, result} ->
        latency = System.monotonic_time(:millisecond) - start_time
        # Ensure we use the routed model if no specific model was returned by the provider
        final_result = Map.put(result, :model_used, result.model_used || routed_model)
        {:ok, Map.put(final_result, :latency_ms, latency)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Analyze an image using a vision model.

  Takes either `image_data` (base64) or `image_url` or both.
  Checks prompt text for sensitive data and routes to local-only if found.

  Options:
    - `temperature`: Generation temperature (default: 0.7)
    - `max_tokens`: Max response tokens (default: 1000)

  Returns: `{:ok, %{completion: analysis, model_used: model, tokens_input: int, tokens_output: int, latency_ms: int}}`
  """
  def complete_vision(image_data_base64, image_url, prompt_text, opts \\ [])
      when (is_binary(image_data_base64) or is_nil(image_data_base64)) and
             (is_binary(image_url) or is_nil(image_url)) and
             is_binary(prompt_text) do
    if is_nil(image_data_base64) and is_nil(image_url) do
      {:error, :no_image_provided}
    else
      run_vision_analysis(image_data_base64, image_url, prompt_text, opts)
    end
  end

  defp run_vision_analysis(image_data_base64, image_url, prompt_text, opts) do
    start_time = System.monotonic_time(:millisecond)
    providers = select_vision_providers(prompt_text)
    Logger.debug("LLM vision routing: chain=#{inspect(providers)}, safety_checked=true")

    case try_vision_providers(providers, image_data_base64, image_url, prompt_text, opts) do
      {:ok, result} ->
        latency = System.monotonic_time(:millisecond) - start_time
        {:ok, Map.put(result, :latency_ms, latency)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp select_vision_providers(prompt_text) do
    if SafetyClassifier.safe_for_cloud?(prompt_text) do
      [:ollama_vision, :anthropic_vision, :openrouter_vision]
    else
      SafetyClassifier.log_decision(
        :contains_sensitive,
        "routing vision to local-only providers"
      )

      [:ollama_vision]
    end
  end

  @doc """
  Direct pass-through to Anthropic API for Claude Code requests.

  Accepts the full Anthropic Messages API payload (messages, tools, system, etc.)
  and forwards it directly to Anthropic, preserving all features like tools and
  system prompts. No complexity scoring — this is for Claude Code itself.

  Provider order and fallbacks are configured via `BOT_ARMY_LLM_CLAUDE_CHAIN` and implemented in
  `BotArmyLlm.ClaudePassthroughChain` (see that module).

  Returns: {:ok, response_body_json_string} | {:error, reason}
  """
  def anthropic_passthrough(payload) when is_map(payload) do
    BotArmyLlm.ClaudePassthroughChain.run(payload)
  end

  @probe_providers [:blackbox, :openrouter, :anthropic]
  @probe_text "Reply with the single word: ok"

  @doc """
  Send one minimal request to a cloud provider whose breaker is open, so the breaker can recover.

  Recovery is not driven by traffic: the chain tries Ollama first, so ordinary requests may
  never reach a cloud breaker. This is the only thing that asks an open cloud breaker for its
  half-open probe. It does nothing unless the breaker is `:open` and its wait has passed.

  Returns `:ok` (the provider answered and its breaker closed), `{:error, reason}` (it did not
  answer, and the breaker counted the failure), or `:skipped` (not open, or not yet due).
  """
  @spec probe_provider(atom()) :: :ok | {:error, term()} | :skipped
  def probe_provider(provider) when provider in @probe_providers do
    if BotArmyLlm.CircuitBreaker.get_state(provider).state == :open do
      case BotArmyLlm.CircuitBreaker.allow?(provider) do
        :ok -> run_probe(provider)
        _not_due -> :skipped
      end
    else
      :skipped
    end
  end

  def probe_provider(_provider), do: :skipped

  defp run_probe(provider) do
    result =
      try do
        call_provider(provider, @probe_text, :light, [])
      rescue
        error -> {:error, {:exception, Exception.message(error)}}
      end

    case result do
      {:ok, _} ->
        BotArmyLlm.CircuitBreaker.record_success(provider)
        Logger.info("[CloudProbe] #{provider} answered; breaker closing")
        :ok

      {:error, reason} ->
        BotArmyLlm.CircuitBreaker.record_failure(provider)
        Logger.warning("[CloudProbe] #{provider} did not answer: #{inspect(reason)}")
        {:error, reason}

      other ->
        BotArmyLlm.CircuitBreaker.record_failure(provider)
        Logger.warning("[CloudProbe] #{provider} unexpected reply: #{inspect(other)}")
        {:error, {:unexpected, other}}
    end
  end

  # Provider chain selection

  @doc false
  @spec resolved_provider_chain() :: list(atom())
  def resolved_provider_chain do
    case Application.get_env(:bot_army_llm, :provider_chain) do
      list when is_list(list) ->
        list

      nil ->
        case BotArmyLlm.Config.get("BOT_ARMY_LLM_PROVIDER_CHAIN") do
          nil -> [:ollama, :blackbox, :openrouter, :anthropic]
          env_str -> parse_provider_chain_string(env_str)
        end
    end
  end

  defp parse_provider_chain_string(str) when is_binary(str) do
    str
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(&String.downcase/1)
    |> Enum.map(fn
      # local_ollama is the local Ollama provider; in a chain it is the same provider as ollama.
      "ollama" -> :ollama
      "local_ollama" -> :ollama
      "blackbox" -> :blackbox
      "openrouter" -> :openrouter
      "anthropic" -> :anthropic
      unknown -> raise ArgumentError, "Unknown provider: #{unknown}"
    end)
    |> Enum.uniq()
  end

  @doc """
  The providers that may serve a given complexity or model type, in order.

  Public because this *is* the promise: `provider_chain(:uncensored)` is
  `[:ollama]` no matter how cloud providers are configured, so an uncensored
  request can never be answered by a model that would refuse it. A local-only
  type may not be silently rerouted by load either — see default_provider_chain/0,
  which drops Ollama when local nodes are busy.
  """
  @spec provider_chain(atom()) :: [atom()]
  def provider_chain(complexity) do
    case complexity do
      :heavy -> heavy_provider_chain()
      :uncensored -> [:ollama]
      _ -> default_provider_chain()
    end
  end

  defp heavy_provider_chain do
    # Check if custom chain is configured, otherwise use default
    chain = resolved_provider_chain()
    if :ollama in chain, do: chain ++ [:ollama], else: chain
  end

  defp default_provider_chain do
    # Check if custom chain is configured
    chain = resolved_provider_chain()

    if health_checker_module().load_acceptable?() do
      # Ensure ollama is first if in chain, otherwise use configured order
      if :ollama in chain do
        [:ollama | List.delete(chain, :ollama)]
      else
        chain
      end
    else
      Logger.info("LLM: Local nodes under load — routing to cloud providers")
      chain
    end
  end

  @doc false
  @spec resolved_embed_provider_chain() :: list(atom())
  def resolved_embed_provider_chain do
    case Application.get_env(:bot_army_llm, :embed_provider_chain) do
      list when is_list(list) ->
        list

      nil ->
        case BotArmyLlm.Config.get("BOT_ARMY_LLM_EMBED_PROVIDER_CHAIN") do
          nil -> [:ollama_embed, :openrouter_embed]
          env_str -> parse_embed_provider_chain_string(env_str)
        end
    end
  end

  defp parse_embed_provider_chain_string(str) when is_binary(str) do
    str
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(&String.downcase/1)
    |> Enum.map(fn
      "ollama" -> :ollama_embed
      "openrouter" -> :openrouter_embed
      "handheld" -> :handheld_embed
      unknown -> raise ArgumentError, "Unknown embed provider: #{unknown}"
    end)
  end

  # A caller that names `source: :local_ollama` gets that provider and no other: the
  # source is a promise about where the request runs, so it never widens to a chain.
  defp apply_source(providers, opts) do
    providers =
      if Keyword.get(opts, :source) == :local_ollama, do: [:local_ollama], else: providers

    BotArmyLlm.ProviderPin.resolve(providers, opts)
  end

  defp drop_failed_providers({:error, _} = refused, _opts), do: refused

  defp drop_failed_providers(providers, opts) when is_list(providers) do
    skip = failed_provider_skip_set(opts)

    if MapSet.size(skip) == 0 do
      providers
    else
      Enum.reject(providers, fn provider ->
        MapSet.member?(skip, provider) or MapSet.member?(skip, Atom.to_string(provider))
      end)
    end
  end

  defp failed_provider_skip_set(opts) do
    (normalize_provider_list(Keyword.get(opts, :failed_providers, [])) ++
       normalize_provider_list(Keyword.get(opts, :skip_providers, [])) ++
       normalize_provider_list(List.wrap(Keyword.get(opts, :provider_failed))))
    |> Enum.flat_map(&provider_token_variants/1)
    |> Enum.reject(&(&1 == ""))
    |> MapSet.new()
  end

  defp normalize_provider_list(values) when is_list(values) do
    Enum.flat_map(values, &normalize_provider_list/1)
  end

  defp normalize_provider_list(value) when is_binary(value) do
    value
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp normalize_provider_list(value) when is_atom(value) do
    [Atom.to_string(value)]
  end

  defp normalize_provider_list(_), do: []

  defp provider_token_variants(token) when is_binary(token) do
    down = String.downcase(String.trim(token))

    cond do
      down == "" ->
        []

      down in ["local_fallback", "deterministic_fallback"] ->
        ["local_fallback", "deterministic_fallback"]

      String.starts_with?(down, ":") ->
        [down, String.trim_leading(down, ":")]

      true ->
        [down, ":" <> down]
    end
  end

  # A node-queue refusal is not a broken provider: the provider is healthy, the
  # node is *busy*. Saying so keeps the cause reachable from the log line, where
  # a bare `:queue_timeout` looks like a timeout against the model.
  defp busy_or(reason) when reason in [:queue_full, :queue_timeout],
    do: {:ollama_node_busy, reason}

  defp busy_or(reason), do: reason

  # Which breaker a request's outcome is counted against. The `:ollama` provider fronts two
  # very different things: local nodes, and ollama.com cloud models (`*:cloud`, `*-cloud`)
  # served through the same daemon. Sharing one breaker let ollama.com's 429s (claude_bridge's
  # cloud chats, 2026-11-29) open the circuit and refuse local-only work for 30-60s. Local-only
  # requests (uncensored type or tier) always use the local key, whatever the model is called.
  @doc false
  @spec breaker_key(atom(), atom(), keyword()) :: atom()
  def breaker_key(:ollama, complexity, opts) do
    cond do
      BotArmyLlm.ModelType.local_only?(complexity) -> :ollama
      Keyword.get(opts, :uncensored_tier) -> :ollama
      BotArmyLlm.ExecutionLane.cloud_model_name?(request_model(complexity, opts)) -> :ollama_cloud
      true -> :ollama
    end
  end

  def breaker_key(provider, _complexity, _opts), do: provider

  defp request_model(complexity, opts) do
    case Keyword.get(opts, :model) do
      model when is_binary(model) and model not in ["", "auto"] ->
        model

      _ ->
        BotArmyLlm.OllamaHealthChecker.configured_model(complexity)
    end
  end

  # Chain traversal

  defp chain_for(text, complexity, opts, allow_cloud_when_sensitive) do
    if SafetyClassifier.safe_for_cloud?(text) or allow_cloud_when_sensitive do
      provider_chain(complexity)
    else
      SafetyClassifier.log_decision(:contains_sensitive, "routing to local-only providers")
      # Local only
      [:ollama]
    end
    |> apply_source(opts)
    |> drop_failed_providers(opts)
  end

  defp try_providers({:error, _reason} = refused, _text, _complexity, _opts), do: refused

  defp try_providers([], _text, _complexity, _opts) do
    {:error, :no_providers_available}
  end

  defp try_providers([provider | rest], text, complexity, opts) do
    key = breaker_key(provider, complexity, opts)

    case BotArmyLlm.CircuitBreaker.allow?(key) do
      :ok ->
        case call_provider(provider, text, complexity, opts) do
          {:ok, result} ->
            BotArmyLlm.CircuitBreaker.record_success(key)

            Logger.info(
              "LLM provider #{provider} succeeded, model=#{result.model_used}#{caller_tag(opts)}"
            )

            {:ok, Map.put(result, :provider, provider)}

          {:error, {:model_not_allowed, _, _} = reason} ->
            {:error, reason}

          {:error, {:model_not_configured, :local_ollama} = reason} ->
            {:error, reason}

          {:error, {:model_not_configured, {:uncensored, _tier}} = reason} ->
            {:error, reason}

          {:error, {:ollama_node_busy, _} = reason} when provider == :local_ollama ->
            Logger.warning("Provider #{provider} busy: #{inspect(reason)}#{caller_tag(opts)}")
            {:error, reason}

          {:error, :rate_limited} ->
            BotArmyLlm.CircuitBreaker.record_failure(key, :rate_limited)
            Logger.warning("Provider #{key} rate limited, trying next#{caller_tag(opts)}")
            try_providers(rest, text, complexity, opts)

          {:error, reason} ->
            BotArmyLlm.CircuitBreaker.record_failure(key, reason)

            Logger.warning(
              "Provider #{key} failed: #{inspect(reason)}, trying next#{caller_tag(opts)}"
            )

            try_providers(rest, text, complexity, opts)
        end

      {:open, retry_after} ->
        Logger.warning("Circuit open for #{key}, retry after #{retry_after}ms#{caller_tag(opts)}")

        try_providers(rest, text, complexity, opts)
    end
  end

  # Provider implementations

  # The model must be on the allowlist; its node comes from the allowlist too, so a
  # caller cannot aim a model at a node that does not hold it.
  defp local_ollama_target(opts) do
    with {:ok, resolved} <- BotArmyLlm.LocalOllama.resolve(opts),
         opts = Keyword.put(opts, :timeout_ms, resolved.timeout_ms),
         {:ok, {node, url}} <-
           BotArmyLlm.LocalOllama.first_usable(candidate_nodes(resolved), fn node ->
             case best_ollama_node_for(:light, Keyword.put(opts, :ollama_node, node)) do
               {:ok, {url, _default_model}} ->
                 case reservation_refusal(node, url, resolved.model) do
                   nil -> {:ok, {node, url}}
                   sentence -> {:error, {:node_reserved, sentence}}
                 end

               {:error, _reason} = refused ->
                 refused
             end
           end) do
      Logger.info(
        "[LocalOllama] #{resolved.model} on #{node || "the best local node"}#{caller_tag(opts)}"
      )

      {:ok, %{url: url, model: resolved.model}, Keyword.put(opts, :ollama_node, node)}
    else
      {:error, {:model_not_allowed, _, _} = reason} -> {:error, reason}
      {:error, {:model_not_configured, :local_ollama} = reason} -> {:error, reason}
      {:error, reason} -> {:error, {:ollama_unavailable, reason}}
    end
  end

  # A node held by a reservation still serves models that fit beside the big one;
  # an oversized model is refused with the lease's own words, because admitting it
  # silently costs the holder a reload (measured: a 48-second goal took 815).
  defp reservation_refusal(node, url, model) when is_binary(model) do
    name = node || BotArmyLlm.OllamaHealthChecker.owner_of_url(url)

    case name && BotArmyLlm.NodeReservation.permit?(to_string(name), model) do
      {:error, sentence} -> sentence
      _ -> nil
    end
  rescue
    _error -> nil
  catch
    _kind, _reason -> nil
  end

  defp reservation_refusal(_node, _url, _model), do: nil

  # A multi-node model is spread across its healthy nodes; a single-node one is that node (nil =
  # the best local node, as before).
  defp candidate_nodes(%{nodes: [_ | _] = nodes}), do: BotArmyLlm.LocalOllama.order_nodes(nodes)
  defp candidate_nodes(%{node: node}), do: [node]

  defp call_provider(:local_ollama, text, _complexity, opts) do
    with {:ok, target, opts} <- local_ollama_target(opts),
         {:ok, answer} <- ollama_call(target.url, target.model, text, opts) do
      {:ok, Map.put(answer, :model_used, target.model)}
    else
      {:error, reason} -> {:error, busy_or(reason)}
    end
  end

  defp call_provider(:ollama, text, complexity, opts) do
    with {:ok, opts} <- BotArmyLlm.UncensoredTier.apply(opts, complexity) do
      call_ollama(text, complexity, opts)
    end
  end

  defp call_provider(:blackbox, text, complexity, opts) do
    api_key = BotArmyLlm.Config.get("BLACKBOX_API_KEY")
    base_url = BotArmyLlm.Config.get("BLACKBOX_BASE_URL", "https://api.blackbox.ai/api/chat")

    model =
      BotArmyLlm.ProviderPin.model_for(:blackbox, opts) || cloud_model(:blackbox, complexity)

    case {api_key, model} do
      {nil, _} -> {:error, :provider_not_configured}
      {_, ""} -> {:error, :model_not_configured}
      {key, m} -> openai_compatible_call(base_url, key, text, m, opts, [])
    end
  end

  defp call_provider(:openrouter, text, complexity, opts) do
    api_key = BotArmyLibraryRuntime.ConfigLoader.get("OPENROUTER_API_KEY")

    base_url =
      BotArmyLlm.Config.get(
        "OPENROUTER_BASE_URL",
        "https://openrouter.ai/api/v1/chat/completions"
      )

    model =
      BotArmyLlm.ProviderPin.model_for(:openrouter, opts) || cloud_model(:openrouter, complexity)

    # OpenRouter requires HTTP-Referer header
    extra_headers = [{"HTTP-Referer", "https://github.com/ergon-automation-labs"}]

    case {api_key, model} do
      {nil, _} ->
        {:error, :provider_not_configured}

      {_, ""} ->
        {:error, :model_not_configured}

      {key, m} ->
        openai_compatible_call(
          base_url,
          key,
          text,
          m,
          opts,
          extra_headers,
          openrouter_fallback_url()
        )
    end
  end

  defp call_provider(:anthropic, text, complexity, opts) do
    api_key = BotArmyLlm.Config.get("ANTHROPIC_API_KEY")

    model =
      BotArmyLlm.ProviderPin.model_for(:anthropic, opts) || cloud_model(:anthropic, complexity)

    case {api_key, model} do
      {nil, _} -> {:error, :provider_not_configured}
      {_, ""} -> {:error, :model_not_configured}
      {key, m} -> anthropic_call(key, text, m, opts)
    end
  end

  defp call_ollama(text, complexity, opts) do
    with {:ok, target} <- ollama_turn(complexity, opts) do
      case ollama_call(target.url, target.model, text, opts) do
        {:ok, answer} -> {:ok, Map.put(answer, :model_used, target.model)}
        {:error, reason} -> {:error, busy_or(reason)}
      end
    end
  end

  # The machine, the URL and the model for one local turn — the one decision both call paths share.
  # The chat path used to call `best_ollama_node_for/2` itself, which is how a tier's `nodes` list
  # could be honoured on a single-turn call and silently ignored on every `llm.request.chat`.
  defp ollama_turn(complexity, opts) do
    case ollama_target(complexity, opts) do
      {:ok, {node, url, default_model}} ->
        requested_model = Keyword.get(opts, :model)

        model =
          if is_binary(requested_model) and requested_model != "auto",
            do: requested_model,
            else: default_model

        # Which machine answered is the question every "why is she slow?" starts with, and a
        # multi-node tier made it unanswerable from the reply: the response carries the model
        # and the provider, never the node. One line here is what turns the latency into a name.
        Logger.info("[ollama] #{model} on #{node || "the best local node"}#{caller_tag(opts)}")

        {:ok, %{node: node, url: url, model: model}}

      {:error, reason} ->
        {:error, {:ollama_unavailable, reason}}
    end
  end

  # A tier that names one node asks for that node; one that names several is a fallback chain, in
  # the pillar's order, and the first machine that will take the turn answers. The list is not
  # rotated here even though `order_nodes/1` exists for it: a tier promises a speed, and the
  # weighted schedule would hand a share of short turns to whichever machine is slower. A node the
  # health view refuses is passed over by name, so the refusal that reaches the caller still says
  # which machines were tried.
  defp ollama_target(complexity, opts) do
    case Keyword.get(opts, :ollama_nodes) do
      [_ | _] = nodes ->
        BotArmyLlm.LocalOllama.first_usable(nodes, fn node ->
          with {:ok, {url, default_model}} <-
                 best_ollama_node_for(complexity, Keyword.put(opts, :ollama_node, node)),
               do: {:ok, {node, url, default_model}}
        end)

      _ ->
        with {:ok, {url, default_model}} <- best_ollama_node_for(complexity, opts),
             do: {:ok, {nil, url, default_model}}
    end
  end

  # Model selection per provider + complexity

  # The uncensored family is local by construction: there is no cloud model name
  # for it. Returning "" lands the provider clauses on
  # {:error, :model_not_configured}, which fails closed — a censored cloud model
  # must never answer an uncensored request, because a refusal reads as a content
  # problem instead of a routing problem.
  defp cloud_model(_provider, :uncensored), do: ""

  defp cloud_model(:blackbox, :light),
    do: BotArmyLibraryRuntime.ConfigLoader.get("BLACKBOX_MODEL_LIGHT", "qwen/qwen3-14b:free")

  defp cloud_model(:blackbox, :medium),
    do: BotArmyLibraryRuntime.ConfigLoader.get("BLACKBOX_MODEL_MEDIUM", "qwen/qwen3-32b:free")

  defp cloud_model(:blackbox, :heavy),
    do:
      BotArmyLibraryRuntime.ConfigLoader.get("BLACKBOX_MODEL_HEAVY", "qwen/qwen3-235b-a22b:free")

  defp cloud_model(:openrouter, :light),
    do: BotArmyLibraryRuntime.ConfigLoader.get("OPENROUTER_MODEL_LIGHT", "qwen/qwen3-4b:free")

  defp cloud_model(:openrouter, :medium),
    do: BotArmyLibraryRuntime.ConfigLoader.get("OPENROUTER_MODEL_MEDIUM", "qwen/qwen3-32b:free")

  defp cloud_model(:openrouter, :heavy),
    do:
      BotArmyLibraryRuntime.ConfigLoader.get(
        "OPENROUTER_MODEL_HEAVY",
        "qwen/qwen3-235b-a22b-2507"
      )

  defp cloud_model(:anthropic, :light),
    do: BotArmyLibraryRuntime.ConfigLoader.get("ANTHROPIC_MODEL_LIGHT", "claude-3-5-haiku-latest")

  defp cloud_model(:anthropic, :medium),
    do:
      BotArmyLibraryRuntime.ConfigLoader.get("ANTHROPIC_MODEL_MEDIUM", "claude-3-5-sonnet-latest")

  defp cloud_model(:anthropic, :heavy),
    do:
      BotArmyLibraryRuntime.ConfigLoader.get("ANTHROPIC_MODEL_HEAVY", "claude-3-5-sonnet-latest")

  # HTTP implementations

  # Who asked, for the log lines that otherwise name only the provider that failed.
  defp caller_tag(opts) do
    case Keyword.get(opts, :caller) do
      value when is_binary(value) and value != "" -> " caller=#{value}"
      _ -> ""
    end
  end

  defp ollama_timeout_ms(opts \\ []) do
    case Keyword.get(opts, :timeout_ms) do
      value when is_integer(value) and value > 0 ->
        value

      _ ->
        parse_timeout_ms(BotArmyLibraryRuntime.ConfigLoader.get("OLLAMA_TIMEOUT_MS"), 15_000)
    end
  end

  defp parse_timeout_ms(nil, default), do: default

  defp parse_timeout_ms(value, default) do
    case Integer.parse(value) do
      {parsed, ""} when parsed > 0 -> parsed
      _ -> default
    end
  end

  defp ollama_call(url, model, text, opts) do
    queued(
      url,
      model,
      fn ->
        if OllamaWireFormat.wire_format() == :openai do
          ollama_call_openai(url, model, text, opts)
        else
          ollama_call_native(url, model, text, opts)
        end
      end,
      opts
    )
  end

  # The chat-with-history body. `think` rides here too: it was honoured on the one-prompt
  # paths only, so a companion's turn (system + recalled turns) reasoned in hidden tokens
  # even when it asked not to (2026-11-29, a 2b spending its whole budget thinking).
  @doc false
  def messages_payload(model, messages, opts, format) do
    %{"model" => model, "messages" => messages, "stream" => false}
    |> deep_merge(think_fields(opts, format))
    |> deep_merge(token_fields(opts, format))
  end

  # Ollama generates until the model stops or the request times out: a small model that loops
  # held a slot for 4-5 minutes on mini (2026-11-29, a 6000-token generation). The caller's cap
  # has to reach the daemon: `options.num_predict` on /api/chat, `max_tokens` on /v1.
  #
  # Only for a request that also said `think: false`. num_predict counts the model's hidden
  # reasoning, and a reasoning model given a cap without that switch spends it all thinking and
  # answers with nothing: measured on mini, the 2b at cap 250 returned 0 characters of content
  # (stop=length), the 4b 5. A caller that has not turned thinking off keeps the old behaviour.
  @doc false
  def token_fields(opts, format) do
    case {Keyword.get(opts, :token_cap), Keyword.get(opts, :think)} do
      {n, false} when is_integer(n) and n > 0 ->
        case format do
          :native -> %{"options" => %{"num_predict" => n}}
          :openai -> %{"max_tokens" => n}
        end

      _ ->
        %{}
    end
  end

  defp deep_merge(a, b),
    do:
      Map.merge(a, b, fn _k, x, y -> if is_map(x) and is_map(y), do: deep_merge(x, y), else: y end)

  # Reasoning models (qwen3.5 and kin) spend a small token budget on hidden thinking and
  # answer with an empty `content`. A caller that wants a short direct answer sends
  # `think: false`; absent means the model's own default.
  @doc false
  def think_fields(opts, :native) do
    case Keyword.get(opts, :think) do
      value when is_boolean(value) -> %{"think" => value}
      _ -> %{}
    end
  end

  def think_fields(opts, :openai) do
    case Keyword.get(opts, :think) do
      false -> %{"reasoning_effort" => "none"}
      _ -> %{}
    end
  end

  # A bounded number of generations per node (see BotArmyLlm.NodeQueue: two, the
  # daemon's own slot count). Wrapping the dispatch — the last thing between us and
  # the hardware — means every local generation is gated, whichever wire format is
  # configured and whichever lane asked. A refusal comes back shaped like a provider
  # error, so a cloud-eligible job still falls through to a cloud provider and a
  # local-only job refuses.
  defp queued(url, model, fun, opts) do
    if BotArmyLlm.ExecutionLane.cloud_model_name?(model) do
      # An Ollama cloud model (`:cloud` / `-cloud`) runs on someone else's hardware; the
      # local GPU slot is not what it waits for, and holding one blocks real local work.
      fun.()
    else
      queue_opts =
        if Keyword.get(opts, :source) == :local_ollama,
          do: [max_waiting: BotArmyLlm.LocalOllama.max_waiting()],
          else: []

      BotArmyLlm.NodeQueue.run(url, BotArmyLlm.NodeQueue.queued_label(), fun, queue_opts)
    end
  end

  defp ollama_call_native(url, model, text, opts) do
    endpoint = "#{url}/api/chat"
    headers = [{"Content-Type", "application/json"}]
    timeout_ms = ollama_timeout_ms(opts)

    payload =
      Jason.encode!(
        %{
          "model" => model,
          "messages" => [%{"role" => "user", "content" => text}],
          "stream" => false
        }
        |> deep_merge(think_fields(opts, :native))
        |> deep_merge(token_fields(opts, :native))
      )

    case HTTPoison.post(endpoint, payload, headers, recv_timeout: timeout_ms, timeout: timeout_ms) do
      {:ok, %HTTPoison.Response{status_code: 200, body: body}} ->
        BotArmyLlm.OllamaUsage.response(body, :native)

      {:ok, %HTTPoison.Response{status_code: status}} ->
        {:error, {:http_error, status}}

      {:error, reason} ->
        {:error, {:connection_error, reason}}
    end
  rescue
    _ -> {:error, :request_failed}
  end

  defp ollama_call_openai(url, model, text, opts) do
    endpoint = "#{OllamaWireFormat.chat_url()}/v1/chat/completions"
    headers = [{"Content-Type", "application/json"}]
    timeout_ms = ollama_timeout_ms(opts)

    payload =
      Jason.encode!(
        %{
          "model" => model,
          "messages" => [%{"role" => "user", "content" => text}],
          "stream" => false
        }
        |> deep_merge(think_fields(opts, :openai))
        |> deep_merge(token_fields(opts, :openai))
      )

    case HTTPoison.post(endpoint, payload, headers, recv_timeout: timeout_ms, timeout: timeout_ms) do
      {:ok, %HTTPoison.Response{status_code: 200, body: body}} ->
        BotArmyLlm.OllamaUsage.response(body, :openai)

      result ->
        if HttpFallback.down?(result) do
          Logger.warning("[headroom-down] ollama chat fell back to native direct")
          ollama_call_native(url, model, text, opts)
        else
          case result do
            {:ok, %HTTPoison.Response{status_code: status}} -> {:error, {:http_error, status}}
            {:error, reason} -> {:error, {:connection_error, reason}}
          end
        end
    end
  rescue
    _ -> {:error, :request_failed}
  end

  # OpenAI-compatible API (blackbox.ai, openrouter)
  defp openai_compatible_call(
         endpoint,
         api_key,
         text,
         model,
         opts,
         extra_headers,
         fallback_url \\ nil
       ) do
    temperature = Keyword.get(opts, :temperature, 0.7)
    max_tokens = Keyword.get(opts, :max_tokens, 1000)

    headers =
      [
        {"Content-Type", "application/json"},
        {"Authorization", "Bearer #{api_key}"}
      ] ++ extra_headers

    payload =
      Jason.encode!(%{
        "model" => model,
        "messages" => [%{"role" => "user", "content" => text}],
        "temperature" => temperature,
        "max_tokens" => max_tokens
      })

    case HttpFallback.post_with_fallback(endpoint, fallback_url, payload, headers,
           recv_timeout: 60_000,
           timeout: 60_000
         ) do
      {:ok, %HTTPoison.Response{status_code: 200, body: body}} ->
        with {:ok, response} <- Jason.decode(body),
             completion when is_binary(completion) <-
               get_in(response, ["choices", Access.at(0), "message", "content"]) do
          {:ok,
           %{
             completion: completion,
             model_used: model,
             tokens_input: get_in(response, ["usage", "prompt_tokens"]) || 0,
             tokens_output: get_in(response, ["usage", "completion_tokens"]) || 0
           }}
        else
          _ -> {:error, :invalid_response_format}
        end

      {:ok, %HTTPoison.Response{status_code: 429}} ->
        {:error, :rate_limited}

      {:ok, %HTTPoison.Response{status_code: status, body: body}} ->
        Logger.warning("OpenAI-compatible call failed: status=#{status}, body=#{body}")
        {:error, {:http_error, status}}

      {:error, reason} ->
        {:error, {:connection_error, reason}}
    end
  rescue
    _ -> {:error, :request_failed}
  end

  defp anthropic_call(api_key, text, model, opts) do
    temperature = Keyword.get(opts, :temperature, 0.7)
    max_tokens = Keyword.get(opts, :max_tokens, 1000)

    headers = [
      {"Content-Type", "application/json"},
      {"x-api-key", api_key},
      {"anthropic-version", "2023-06-01"}
    ]

    payload =
      Jason.encode!(%{
        "model" => model,
        "max_tokens" => max_tokens,
        "temperature" => temperature,
        "messages" => [%{"role" => "user", "content" => text}]
      })

    case HttpFallback.post_with_fallback(
           anthropic_url(),
           anthropic_fallback_url(),
           payload,
           headers,
           recv_timeout: 60_000,
           timeout: 60_000
         ) do
      {:ok, %HTTPoison.Response{status_code: 200, body: body}} ->
        with {:ok, response} <- Jason.decode(body),
             text_block when is_binary(text_block) <-
               response
               |> Map.get("content", [])
               |> Enum.find(&(&1["type"] == "text"))
               |> then(& &1["text"]) do
          {:ok,
           %{
             completion: text_block,
             model_used: model,
             tokens_input: get_in(response, ["usage", "input_tokens"]) || 0,
             tokens_output: get_in(response, ["usage", "output_tokens"]) || 0
           }}
        else
          _ -> {:error, :invalid_response_format}
        end

      {:ok, %HTTPoison.Response{status_code: 429}} ->
        {:error, :rate_limited}

      {:ok, %HTTPoison.Response{status_code: status}} ->
        {:error, {:http_error, status}}

      {:error, reason} ->
        {:error, {:connection_error, reason}}
    end
  rescue
    _ -> {:error, :request_failed}
  end

  # Messages-based provider chain traversal (for conversations)

  defp try_providers_messages({:error, _reason} = refused, _messages, _complexity, _opts),
    do: refused

  defp try_providers_messages([], _messages, _complexity, _opts) do
    {:error, :no_providers_available}
  end

  defp try_providers_messages([provider | rest], messages, complexity, opts) do
    key = breaker_key(provider, complexity, opts)

    case BotArmyLlm.CircuitBreaker.allow?(key) do
      :ok ->
        case call_provider_messages(provider, messages, complexity, opts) do
          {:ok, result} ->
            BotArmyLlm.CircuitBreaker.record_success(key)

            Logger.info(
              "LLM provider #{provider} succeeded (messages), model=#{result.model_used}#{caller_tag(opts)}"
            )

            {:ok, Map.put(result, :provider, provider)}

          {:error, {:model_not_allowed, _, _} = reason} ->
            {:error, reason}

          {:error, {:model_not_configured, :local_ollama} = reason} ->
            {:error, reason}

          {:error, {:model_not_configured, {:uncensored, _tier}} = reason} ->
            {:error, reason}

          {:error, {:ollama_node_busy, _} = reason} when provider == :local_ollama ->
            Logger.warning("Provider #{provider} busy: #{inspect(reason)}#{caller_tag(opts)}")
            {:error, reason}

          {:error, :rate_limited} ->
            BotArmyLlm.CircuitBreaker.record_failure(key, :rate_limited)

            Logger.warning(
              "Provider #{key} rate limited (messages), trying next#{caller_tag(opts)}"
            )

            try_providers_messages(rest, messages, complexity, opts)

          {:error, reason} ->
            BotArmyLlm.CircuitBreaker.record_failure(key, reason)

            Logger.warning(
              "Provider #{key} failed (messages): #{inspect(reason)}, trying next#{caller_tag(opts)}"
            )

            try_providers_messages(rest, messages, complexity, opts)
        end

      {:open, retry_after} ->
        Logger.warning(
          "Circuit open for #{key} (messages), retry after #{retry_after}ms#{caller_tag(opts)}"
        )

        try_providers_messages(rest, messages, complexity, opts)
    end
  end

  defp call_provider_messages(:local_ollama, messages, _complexity, opts) do
    with {:ok, target, opts} <- local_ollama_target(opts),
         {:ok, answer} <- ollama_call_messages(target.url, target.model, messages, opts) do
      {:ok, Map.put(answer, :model_used, target.model)}
    else
      {:error, reason} -> {:error, busy_or(reason)}
    end
  end

  defp call_provider_messages(:ollama, messages, complexity, opts) do
    with {:ok, opts} <- BotArmyLlm.UncensoredTier.apply(opts, complexity) do
      call_ollama_messages(messages, complexity, opts)
    end
  end

  defp call_provider_messages(:blackbox, messages, complexity, opts) do
    api_key = BotArmyLlm.Config.get("BLACKBOX_API_KEY")
    base_url = BotArmyLlm.Config.get("BLACKBOX_BASE_URL", "https://api.blackbox.ai/api/chat")

    model =
      BotArmyLlm.ProviderPin.model_for(:blackbox, opts) || cloud_model(:blackbox, complexity)

    case {api_key, model} do
      {nil, _} -> {:error, :provider_not_configured}
      {_, ""} -> {:error, :model_not_configured}
      {key, m} -> openai_compatible_call_messages(base_url, key, messages, m, opts, [])
    end
  end

  defp call_provider_messages(:openrouter, messages, complexity, opts) do
    api_key = BotArmyLibraryRuntime.ConfigLoader.get("OPENROUTER_API_KEY")

    base_url =
      BotArmyLlm.Config.get(
        "OPENROUTER_BASE_URL",
        "https://openrouter.ai/api/v1/chat/completions"
      )

    model =
      BotArmyLlm.ProviderPin.model_for(:openrouter, opts) || cloud_model(:openrouter, complexity)

    extra_headers = [{"HTTP-Referer", "https://github.com/ergon-automation-labs"}]

    case {api_key, model} do
      {nil, _} ->
        {:error, :provider_not_configured}

      {_, ""} ->
        {:error, :model_not_configured}

      {key, m} ->
        openai_compatible_call_messages(
          base_url,
          key,
          messages,
          m,
          opts,
          extra_headers,
          openrouter_fallback_url()
        )
    end
  end

  defp call_provider_messages(:anthropic, messages, complexity, opts) do
    api_key = BotArmyLlm.Config.get("ANTHROPIC_API_KEY")

    model =
      BotArmyLlm.ProviderPin.model_for(:anthropic, opts) || cloud_model(:anthropic, complexity)

    case {api_key, model} do
      {nil, _} -> {:error, :provider_not_configured}
      {_, ""} -> {:error, :model_not_configured}
      {key, m} -> anthropic_call_messages(key, messages, m, opts)
    end
  end

  defp call_provider_messages(_, _messages, _complexity, _opts) do
    {:error, :unknown_provider}
  end

  defp call_ollama_messages(messages, complexity, opts) do
    # Mirrors call_provider/4 — the multi-turn path used by llm.request.chat was
    # pinned to :medium and dropped opts[:model] entirely, so a caller could not
    # choose a model or a node on the chat path. It must also resolve through
    # ollama_turn/2: a tier that lists several nodes is a fallback chain, and the chat
    # path is the one every bot and every character actually uses.
    with {:ok, target} <- ollama_turn(complexity, opts) do
      case ollama_call_messages(target.url, target.model, messages, opts) do
        {:ok, answer} -> {:ok, Map.put(answer, :model_used, target.model)}
        {:error, reason} -> {:error, busy_or(reason)}
      end
    end
  end

  defp ollama_call_messages(url, model, messages, opts \\ []) do
    queued(
      url,
      model,
      fn ->
        if OllamaWireFormat.wire_format() == :openai do
          ollama_call_messages_openai(url, model, messages, opts)
        else
          ollama_call_messages_native(url, model, messages, opts)
        end
      end,
      opts
    )
  end

  defp ollama_call_messages_native(url, model, messages, opts) do
    endpoint = "#{url}/api/chat"
    headers = [{"Content-Type", "application/json"}]
    timeout_ms = ollama_timeout_ms(opts)

    payload =
      Jason.encode!(messages_payload(model, messages, opts, :native))

    case HTTPoison.post(endpoint, payload, headers, recv_timeout: timeout_ms, timeout: timeout_ms) do
      {:ok, %HTTPoison.Response{status_code: 200, body: body}} ->
        BotArmyLlm.OllamaUsage.response(body, :native)

      {:ok, %HTTPoison.Response{status_code: status}} ->
        {:error, {:http_error, status}}

      {:error, reason} ->
        {:error, {:connection_error, reason}}
    end
  rescue
    _ -> {:error, :request_failed}
  end

  defp ollama_call_messages_openai(url, model, messages, opts) do
    endpoint = "#{OllamaWireFormat.chat_url()}/v1/chat/completions"
    headers = [{"Content-Type", "application/json"}]
    timeout_ms = ollama_timeout_ms(opts)

    payload =
      Jason.encode!(messages_payload(model, messages, opts, :openai))

    case HTTPoison.post(endpoint, payload, headers, recv_timeout: timeout_ms, timeout: timeout_ms) do
      {:ok, %HTTPoison.Response{status_code: 200, body: body}} ->
        BotArmyLlm.OllamaUsage.response(body, :openai)

      result ->
        if HttpFallback.down?(result) do
          Logger.warning("[headroom-down] ollama chat fell back to native direct")
          ollama_call_messages_native(url, model, messages, opts)
        else
          case result do
            {:ok, %HTTPoison.Response{status_code: status}} -> {:error, {:http_error, status}}
            {:error, reason} -> {:error, {:connection_error, reason}}
          end
        end
    end
  rescue
    _ -> {:error, :request_failed}
  end

  defp openai_compatible_call_messages(
         endpoint,
         api_key,
         messages,
         model,
         opts,
         extra_headers,
         fallback_url \\ nil
       ) do
    temperature = Keyword.get(opts, :temperature, 0.7)
    max_tokens = Keyword.get(opts, :max_tokens, 1000)

    headers =
      [
        {"Content-Type", "application/json"},
        {"Authorization", "Bearer #{api_key}"}
      ] ++ extra_headers

    payload =
      Jason.encode!(%{
        "model" => model,
        "messages" => messages,
        "temperature" => temperature,
        "max_tokens" => max_tokens
      })

    case HttpFallback.post_with_fallback(endpoint, fallback_url, payload, headers,
           recv_timeout: 60_000,
           timeout: 60_000
         ) do
      {:ok, %HTTPoison.Response{status_code: 200, body: body}} ->
        with {:ok, response} <- Jason.decode(body),
             completion when is_binary(completion) <-
               get_in(response, ["choices", Access.at(0), "message", "content"]) do
          {:ok,
           %{
             completion: completion,
             model_used: model,
             tokens_input: get_in(response, ["usage", "prompt_tokens"]) || 0,
             tokens_output: get_in(response, ["usage", "completion_tokens"]) || 0
           }}
        else
          _ -> {:error, :invalid_response_format}
        end

      {:ok, %HTTPoison.Response{status_code: 429}} ->
        {:error, :rate_limited}

      {:ok, %HTTPoison.Response{status_code: status, body: body}} ->
        Logger.warning("OpenAI-compatible call failed: status=#{status}, body=#{body}")
        {:error, {:http_error, status}}

      {:error, reason} ->
        {:error, {:connection_error, reason}}
    end
  rescue
    _ -> {:error, :request_failed}
  end

  defp anthropic_call_messages(api_key, messages, model, opts) do
    temperature = Keyword.get(opts, :temperature, 0.7)
    max_tokens = Keyword.get(opts, :max_tokens, 1000)

    headers = [
      {"Content-Type", "application/json"},
      {"x-api-key", api_key},
      {"anthropic-version", "2023-06-01"}
    ]

    payload =
      Jason.encode!(%{
        "model" => model,
        "max_tokens" => max_tokens,
        "temperature" => temperature,
        "messages" => messages
      })

    case HttpFallback.post_with_fallback(
           anthropic_url(),
           anthropic_fallback_url(),
           payload,
           headers,
           recv_timeout: 60_000,
           timeout: 60_000
         ) do
      {:ok, %HTTPoison.Response{status_code: 200, body: body}} ->
        with {:ok, response} <- Jason.decode(body),
             text_block when is_binary(text_block) <-
               response
               |> Map.get("content", [])
               |> Enum.find(&(&1["type"] == "text"))
               |> then(& &1["text"]) do
          {:ok,
           %{
             completion: text_block,
             model_used: model,
             tokens_input: get_in(response, ["usage", "input_tokens"]) || 0,
             tokens_output: get_in(response, ["usage", "output_tokens"]) || 0
           }}
        else
          _ -> {:error, :invalid_response_format}
        end

      {:ok, %HTTPoison.Response{status_code: 429}} ->
        {:error, :rate_limited}

      {:ok, %HTTPoison.Response{status_code: status}} ->
        {:error, {:http_error, status}}

      {:error, reason} ->
        {:error, {:connection_error, reason}}
    end
  rescue
    _ -> {:error, :request_failed}
  end

  # Vision provider chain traversal

  defp try_vision_providers([], _image_data, _image_url, _prompt, _opts) do
    {:error, :no_providers_available}
  end

  defp try_vision_providers([provider | rest], image_data, image_url, prompt, opts) do
    case call_vision_provider(provider, image_data, image_url, prompt, opts) do
      {:ok, result} ->
        Logger.info("LLM vision provider #{provider} succeeded, model=#{result.model_used}")
        {:ok, Map.put(result, :provider, provider)}

      {:error, reason} ->
        Logger.warning("Vision provider #{provider} failed: #{inspect(reason)}, trying next")
        try_vision_providers(rest, image_data, image_url, prompt, opts)
    end
  end

  defp call_vision_provider(:ollama_vision, image_data, _image_url, prompt, _opts) do
    case health_checker_module().best_ollama_node(:heavy) do
      {:ok, {url, _}} ->
        model = BotArmyLibraryRuntime.ConfigLoader.get("OLLAMA_VISION_MODEL", "llava:latest")

        case ollama_vision_call(url, model, image_data, prompt) do
          {:ok, analysis} -> {:ok, %{completion: analysis, model_used: model}}
          {:error, reason} -> {:error, reason}
        end

      {:error, reason} ->
        {:error, {:ollama_unavailable, reason}}
    end
  end

  defp call_vision_provider(:anthropic_vision, image_data, _image_url, prompt, opts) do
    api_key = BotArmyLibraryRuntime.ConfigLoader.get("ANTHROPIC_API_KEY")

    model =
      BotArmyLibraryRuntime.ConfigLoader.get("ANTHROPIC_MODEL_HEAVY", "claude-3-5-sonnet-latest")

    case api_key do
      nil -> {:error, :provider_not_configured}
      key -> anthropic_vision_call(key, model, image_data, prompt, opts)
    end
  end

  defp call_vision_provider(:openrouter_vision, image_data, image_url, prompt, opts) do
    api_key = BotArmyLibraryRuntime.ConfigLoader.get("OPENROUTER_API_KEY")

    model =
      BotArmyLibraryRuntime.ConfigLoader.get("OPENROUTER_VISION_MODEL", "openai/gpt-4-vision")

    case api_key do
      nil -> {:error, :provider_not_configured}
      key -> openrouter_vision_call(key, model, image_data, image_url, prompt, opts)
    end
  end

  defp call_vision_provider(_provider, _image_data, _image_url, _prompt, _opts) do
    {:error, :unknown_provider}
  end

  defp ollama_vision_call(url, model, image_data, prompt) when is_binary(image_data) do
    endpoint = "#{url}/api/chat"
    headers = [{"Content-Type", "application/json"}]
    timeout_ms = ollama_timeout_ms()

    payload =
      Jason.encode!(%{
        "model" => model,
        "messages" => [
          %{
            "role" => "user",
            "content" => prompt,
            "images" => [image_data]
          }
        ],
        "stream" => false
      })

    case HTTPoison.post(endpoint, payload, headers, recv_timeout: timeout_ms, timeout: timeout_ms) do
      {:ok, %HTTPoison.Response{status_code: 200, body: body}} ->
        with {:ok, response} <- Jason.decode(body),
             analysis when is_binary(analysis) <- get_in(response, ["message", "content"]) do
          {:ok, analysis}
        else
          _ -> {:error, :invalid_response_format}
        end

      {:ok, %HTTPoison.Response{status_code: status}} ->
        {:error, {:http_error, status}}

      {:error, reason} ->
        {:error, {:connection_error, reason}}
    end
  rescue
    _ -> {:error, :request_failed}
  end

  defp ollama_vision_call(_url, _model, nil, _prompt) do
    {:error, :no_image_data}
  end

  defp anthropic_vision_call(api_key, model, image_data, prompt, opts) do
    temperature = Keyword.get(opts, :temperature, 0.7)
    max_tokens = Keyword.get(opts, :max_tokens, 2000)

    headers = [
      {"Content-Type", "application/json"},
      {"x-api-key", api_key},
      {"anthropic-version", "2023-06-01"}
    ]

    # Build content array with image if provided
    content =
      if is_binary(image_data) do
        [
          %{
            "type" => "image",
            "source" => %{
              "type" => "base64",
              "media_type" => "image/png",
              "data" => image_data
            }
          },
          %{"type" => "text", "text" => prompt}
        ]
      else
        [%{"type" => "text", "text" => prompt}]
      end

    payload =
      Jason.encode!(%{
        "model" => model,
        "max_tokens" => max_tokens,
        "temperature" => temperature,
        "messages" => [%{"role" => "user", "content" => content}]
      })

    case HttpFallback.post_with_fallback(
           anthropic_url(),
           anthropic_fallback_url(),
           payload,
           headers,
           recv_timeout: 60_000,
           timeout: 60_000
         ) do
      {:ok, %HTTPoison.Response{status_code: 200, body: body}} ->
        with {:ok, response} <- Jason.decode(body),
             text_block when is_binary(text_block) <-
               response
               |> Map.get("content", [])
               |> Enum.find(&(&1["type"] == "text"))
               |> then(& &1["text"]) do
          {:ok,
           %{
             completion: text_block,
             model_used: model,
             tokens_input: get_in(response, ["usage", "input_tokens"]) || 0,
             tokens_output: get_in(response, ["usage", "output_tokens"]) || 0
           }}
        else
          _ -> {:error, :invalid_response_format}
        end

      {:ok, %HTTPoison.Response{status_code: 429}} ->
        {:error, :rate_limited}

      {:ok, %HTTPoison.Response{status_code: status}} ->
        {:error, {:http_error, status}}

      {:error, reason} ->
        {:error, {:connection_error, reason}}
    end
  rescue
    _ -> {:error, :request_failed}
  end

  defp openrouter_vision_call(api_key, model, image_data, image_url, prompt, opts) do
    temperature = Keyword.get(opts, :temperature, 0.7)
    max_tokens = Keyword.get(opts, :max_tokens, 2000)

    headers = build_openrouter_headers(api_key)
    content = build_vision_content(image_data, image_url, prompt)

    payload =
      Jason.encode!(%{
        "model" => model,
        "messages" => [%{"role" => "user", "content" => content}],
        "temperature" => temperature,
        "max_tokens" => max_tokens
      })

    make_openrouter_vision_request(payload, headers, model)
  rescue
    _ -> {:error, :request_failed}
  end

  defp build_openrouter_headers(api_key) do
    [
      {"Content-Type", "application/json"},
      {"Authorization", "Bearer #{api_key}"},
      {"HTTP-Referer", "https://github.com/ergon-automation-labs"}
    ]
  end

  defp build_vision_content(image_data, image_url, prompt) do
    case {is_binary(image_data), is_binary(image_url)} do
      {true, _} ->
        [
          %{
            "type" => "image_url",
            "image_url" => %{"url" => "data:image/png;base64,#{image_data}"}
          },
          %{"type" => "text", "text" => prompt}
        ]

      {false, true} ->
        [
          %{"type" => "image_url", "image_url" => %{"url" => image_url}},
          %{"type" => "text", "text" => prompt}
        ]

      _ ->
        [%{"type" => "text", "text" => prompt}]
    end
  end

  defp make_openrouter_vision_request(payload, headers, model) do
    case HTTPoison.post(
           "https://openrouter.ai/api/v1/chat/completions",
           payload,
           headers,
           recv_timeout: 60_000,
           timeout: 60_000
         ) do
      {:ok, %HTTPoison.Response{status_code: 200, body: body}} ->
        parse_openrouter_vision_response(body, model)

      {:ok, %HTTPoison.Response{status_code: 429}} ->
        {:error, :rate_limited}

      {:ok, %HTTPoison.Response{status_code: status, body: body}} ->
        Logger.warning("OpenRouter vision call failed: status=#{status}, body=#{body}")
        {:error, {:http_error, status}}

      {:error, reason} ->
        {:error, {:connection_error, reason}}
    end
  end

  defp parse_openrouter_vision_response(body, model) do
    with {:ok, response} <- Jason.decode(body),
         analysis when is_binary(analysis) <-
           get_in(response, ["choices", Access.at(0), "message", "content"]) do
      {:ok,
       %{
         completion: analysis,
         model_used: model,
         tokens_input: get_in(response, ["usage", "prompt_tokens"]) || 0,
         tokens_output: get_in(response, ["usage", "completion_tokens"]) || 0
       }}
    else
      _ -> {:error, :invalid_response_format}
    end
  end

  # Embedding providers

  defp try_embed_providers(providers, text, ollama_model, openrouter_model) do
    case try_embed_chain(providers, text, ollama_model, openrouter_model) do
      {:ok, result} ->
        Logger.info("Embedding provider succeeded, model=#{result.model_used}")
        {:ok, result}

      {:error, reason} ->
        Logger.warning("All embedding providers failed: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp try_embed_chain([], _text, _ollama_model, _openrouter_model) do
    {:error, :no_providers_available}
  end

  defp try_embed_chain([provider | rest], text, ollama_model, openrouter_model) do
    model_for_call =
      case provider do
        :ollama_embed -> ollama_model
        :handheld_embed -> ollama_model
        :openrouter_embed -> openrouter_model
      end

    cb_provider =
      case provider do
        :ollama_embed -> :ollama
        :handheld_embed -> :handheld
        :openrouter_embed -> :openrouter
      end

    if BotArmyLlm.CircuitBreaker.allow?(cb_provider) == :ok do
      case call_embed_provider(provider, text, model_for_call) do
        {:ok, result} ->
          BotArmyLlm.CircuitBreaker.record_success(cb_provider)
          {:ok, Map.put(result, :model_used, model_for_call)}

        {:error, :rate_limited} ->
          BotArmyLlm.CircuitBreaker.record_failure(cb_provider, :rate_limited)
          Logger.warning("Embed provider #{provider} rate limited, trying next")
          Process.sleep(100)
          try_embed_chain(rest, text, ollama_model, openrouter_model)

        {:error, reason} ->
          BotArmyLlm.CircuitBreaker.record_failure(cb_provider, reason)
          Logger.warning("Embed provider #{provider} failed: #{inspect(reason)}, trying next")
          try_embed_chain(rest, text, ollama_model, openrouter_model)
      end
    else
      Logger.warning("Embed provider #{provider} circuit open, skipping")
      try_embed_chain(rest, text, ollama_model, openrouter_model)
    end
  end

  defp call_embed_provider(:ollama_embed, text, model) do
    case health_checker_module().best_ollama_node(:light) do
      {:ok, {url, _}} ->
        ollama_embed_call(url, model, text)

      {:error, reason} ->
        {:error, {:ollama_unavailable, reason}}
    end
  end

  defp call_embed_provider(:handheld_embed, text, model) do
    case BotArmyLlm.EmbeddingConfig.handheld_embed_urls() do
      [] -> {:error, :provider_not_configured}
      urls -> handheld_embed_pool(rotate_handheld(urls), model, text, nil)
    end
  end

  defp call_embed_provider(:openrouter_embed, text, model) do
    api_key = BotArmyLibraryRuntime.ConfigLoader.get("OPENROUTER_API_KEY")

    case api_key do
      nil -> {:error, :provider_not_configured}
      key -> openrouter_embed_call(key, model, text)
    end
  end

  defp ollama_embed_call(url, model, text) do
    endpoint = "#{url}/api/embed"
    headers = [{"Content-Type", "application/json"}]
    timeout_ms = EmbeddingConfig.ollama_embed_timeout_ms()

    payload =
      Jason.encode!(%{
        "model" => model,
        "input" => text
      })

    started = System.monotonic_time(:millisecond)

    case HTTPoison.post(endpoint, payload, headers, recv_timeout: timeout_ms, timeout: timeout_ms) do
      {:ok, %HTTPoison.Response{status_code: 200, body: body}} ->
        with {:ok, response} <- Jason.decode(body),
             {:ok, embedding} <- extract_ollama_embedding(response) do
          count_work(url, "embed", 1, response["prompt_eval_count"], started)
          {:ok, %{embedding: embedding}}
        else
          _ -> {:error, :invalid_response_format}
        end

      {:ok, %HTTPoison.Response{status_code: status}} ->
        {:error, {:http_error, status}}

      {:error, reason} ->
        {:error, {:connection_error, reason}}
    end
  rescue
    _ -> {:error, :request_failed}
  end

  # Ollama has returned both of these shapes across versions/endpoints:
  #   %{ "embedding" => [float, ...] }
  #   %{ "embeddings" => [[float, ...], ...] }
  defp extract_ollama_embedding(%{"embedding" => embedding}) when is_list(embedding),
    do: {:ok, embedding}

  defp extract_ollama_embedding(%{"embeddings" => [embedding | _]}) when is_list(embedding),
    do: {:ok, embedding}

  defp extract_ollama_embedding(_), do: {:error, :invalid_response_format}

  # Handheld llama-server (`--embedding --pooling mean`) speaks OpenAI /v1/embeddings.
  #
  # The pool is ordered by preference and every host after the first is a fallback:
  # a dead or sleeping host costs `handheld_connect_timeout_ms`, not the whole
  # embedding timeout, and the next host answers. This is what lets the Steam Deck be
  # the fast first choice and the Nova be spare capacity with no failover logic above.
  defp handheld_embed_pool([], _model, _text, last_error) do
    last_error || {:error, :no_handheld_hosts}
  end

  # Each host has its own breaker. The pool's `:handheld` breaker sees the pool succeed
  # whenever any host answers, so without these a slept Deck behind a live Nova was asked
  # on every rotation turn and its connect timeout paid each time (2026-12-17).
  defp handheld_embed_pool([url | rest], model, text, last_error) do
    key = "handheld_host:" <> url
    BotArmyLlm.CircuitBreaker.ensure_started(key)

    case BotArmyLlm.CircuitBreaker.allow?(key) do
      :ok ->
        case handheld_embed_call(url, model, text) do
          {:ok, result} ->
            BotArmyLlm.CircuitBreaker.record_success(key)
            {:ok, result}

          {:error, reason} ->
            BotArmyLlm.CircuitBreaker.record_failure(key)
            Logger.debug("Handheld embed host #{url} failed: #{inspect(reason)}")
            handheld_embed_pool(rest, model, text, {:error, reason})
        end

      {:open, _retry_after_ms} ->
        handheld_embed_pool(
          rest,
          model,
          text,
          last_error || {:error, {:handheld_host_benched, url}}
        )
    end
  end

  # Rotation, not load measurement: the hosts are not instrumented and this client
  # has no queue depth to read, so any "least loaded" claim here would be invented.
  # A counter is enough to stop one host from sitting idle the whole day.
  defp rotate_handheld([_] = urls), do: urls

  defp rotate_handheld(urls) do
    case BotArmyLlm.EmbeddingConfig.handheld_routing() do
      :failover ->
        urls

      :rotate ->
        # Round-robin, not a coin flip. The previous version took
        # `rem(:erlang.unique_integer([:positive]), 2)`, which reads as "pick a host
        # at random" but is actually "read the parity of a global counter": when
        # another process increments that counter once between each of this
        # process's calls, every call lands on the same parity and the whole pool
        # drains to one host — the exact failure the pool exists to prevent. The
        # rotation test caught it at 18:37 on 2026-12-17 as an intermittent
        # `hits_a > 0 and hits_b > 0`.
        #
        # A turn order is global on purpose: a short-lived caller process (the proxy
        # handles one message per process) that kept its own counter would always
        # start at the Deck and starve the Nova.
        turn = :atomics.add_get(handheld_rotator(), 1, 1) - 1
        offset = rem(turn, length(urls))
        Enum.drop(urls, offset) ++ Enum.take(urls, offset)
    end
  end

  defp handheld_rotator do
    key = {__MODULE__, :handheld_rotator}

    case :persistent_term.get(key, nil) do
      nil ->
        ref = :atomics.new(1, signed: false)
        :persistent_term.put(key, ref)
        ref

      ref ->
        ref
    end
  end

  @doc false
  # Test support: restart the pool's turn order, so a two-host test can assert an
  # exact split instead of hoping the coin lands on both sides.
  def reset_handheld_rotation do
    :atomics.put(handheld_rotator(), 1, 0)
    :ok
  end

  defp handheld_embed_call(url, model, text) do
    endpoint = "#{url}/v1/embeddings"
    headers = [{"Content-Type", "application/json"}]
    timeout_ms = BotArmyLlm.EmbeddingConfig.handheld_embed_timeout_ms()
    connect_timeout_ms = BotArmyLlm.EmbeddingConfig.handheld_connect_timeout_ms()

    payload = Jason.encode!(%{"model" => model, "input" => text})
    started = System.monotonic_time(:millisecond)

    case HTTPoison.post(endpoint, payload, headers,
           recv_timeout: timeout_ms,
           timeout: connect_timeout_ms
         ) do
      {:ok, %HTTPoison.Response{status_code: 200, body: body}} ->
        case Jason.decode(body) do
          {:ok, %{"data" => [%{"embedding" => embedding} | _]} = response}
          when is_list(embedding) ->
            count_work(url, "embed", 1, get_in(response, ["usage", "prompt_tokens"]), started)
            {:ok, %{embedding: embedding}}

          _ ->
            {:error, :invalid_response_format}
        end

      {:ok, %HTTPoison.Response{status_code: status}} ->
        {:error, {:http_error, status}}

      {:error, reason} ->
        {:error, {:connection_error, reason}}
    end
  rescue
    _ -> {:error, :request_failed}
  end

  # One call, one host: a reranker has no pool. Two hosts would answer the same
  # pair with two different orders, and falling through mid-request would produce a
  # ranking that belongs to neither — the caller would rather have vector order.
  defp handheld_rerank_call(url, query, documents, opts) do
    endpoint = "#{url}/rerank"
    timeout_ms = RerankConfig.rerank_timeout_ms()
    connect_timeout_ms = RerankConfig.rerank_connect_timeout_ms()
    start_time = System.monotonic_time(:millisecond)

    payload =
      Jason.encode!(%{
        "model" => Keyword.get(opts, :model, "bge-reranker"),
        "query" => query,
        "documents" => documents,
        "top_n" => length(documents)
      })

    case HTTPoison.post(endpoint, payload, [{"Content-Type", "application/json"}],
           recv_timeout: timeout_ms,
           timeout: connect_timeout_ms
         ) do
      {:ok, %HTTPoison.Response{status_code: 200, body: body}} ->
        case decode_rerank(body) do
          {:ok, ranked} ->
            Logger.debug(
              "Rerank: #{length(documents)} candidates in " <>
                "#{System.monotonic_time(:millisecond) - start_time}ms"
            )

            count_work(url, "rerank", length(documents), rerank_tokens(body), start_time)
            {:ok, ranked}

          {:error, reason} ->
            {:error, reason}
        end

      {:ok, %HTTPoison.Response{status_code: status}} ->
        {:error, {:http_error, status}}

      {:error, reason} ->
        {:error, {:connection_error, reason}}
    end
  rescue
    _ -> {:error, :request_failed}
  end

  # Both reply shapes the host can produce: `/rerank` nests `results` and calls the
  # number `relevance_score`; `/v1/rerank` returns a bare array of `score`. Accepting
  # both costs three lines and means a future `--rerank` flag change on the host is
  # not a client outage.
  defp decode_rerank(body) do
    case Jason.decode(body) do
      {:ok, %{"results" => results}} when is_list(results) -> to_ranking(results)
      {:ok, results} when is_list(results) -> to_ranking(results)
      {:ok, _} -> {:error, :invalid_response_format}
      {:error, _} -> {:error, :invalid_response_format}
    end
  end

  defp rerank_tokens(body) do
    case Jason.decode(body) do
      {:ok, %{"usage" => %{"prompt_tokens" => n}}} when is_integer(n) -> n
      {:ok, %{"usage" => %{"total_tokens" => n}}} when is_integer(n) -> n
      _ -> nil
    end
  end

  defp count_work(url, kind, items, tokens, started_ms) do
    BotArmyLlm.Contribution.record(
      url,
      kind,
      items,
      tokens,
      System.monotonic_time(:millisecond) - started_ms
    )
  end

  defp to_ranking(results) do
    ranking =
      Enum.map(results, fn
        %{"index" => index, "relevance_score" => score}
        when is_integer(index) and is_number(score) ->
          %{index: index, score: score * 1.0}

        %{"index" => index, "score" => score}
        when is_integer(index) and is_number(score) ->
          %{index: index, score: score * 1.0}

        _ ->
          nil
      end)

    if Enum.any?(ranking, &is_nil/1) do
      {:error, :invalid_response_format}
    else
      {:ok, Enum.sort_by(ranking, & &1.score, :desc)}
    end
  end

  defp openrouter_embed_call(api_key, model, text) do
    url = EmbeddingConfig.openrouter_embeddings_url()
    timeout_ms = EmbeddingConfig.openrouter_embed_timeout_ms()

    headers = [
      {"Content-Type", "application/json"},
      {"Authorization", "Bearer #{api_key}"},
      {"HTTP-Referer", "https://github.com/ergon-automation-labs"}
    ]

    payload =
      Jason.encode!(%{
        "model" => model,
        "input" => text
      })

    started = System.monotonic_time(:millisecond)

    case HTTPoison.post(
           url,
           payload,
           headers,
           recv_timeout: timeout_ms,
           timeout: timeout_ms
         ) do
      {:ok, %HTTPoison.Response{status_code: 200, body: body}} ->
        with {:ok, response} <- Jason.decode(body),
             embedding when is_list(embedding) <-
               get_in(response, ["data", Access.at(0), "embedding"]) do
          count_work(url, "embed", 1, get_in(response, ["usage", "prompt_tokens"]), started)
          {:ok, %{embedding: embedding}}
        else
          _ -> {:error, :invalid_response_format}
        end

      {:ok, %HTTPoison.Response{status_code: 429}} ->
        {:error, :rate_limited}

      {:ok, %HTTPoison.Response{status_code: status}} ->
        {:error, {:http_error, status}}

      {:error, reason} ->
        {:error, {:connection_error, reason}}
    end
  rescue
    _ -> {:error, :request_failed}
  end
end
