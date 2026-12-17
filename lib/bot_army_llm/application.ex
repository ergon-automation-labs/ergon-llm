defmodule BotArmyLlm.Application do
  @moduledoc """
  BotArmyLlm application supervisor.

  Manages LLM bot services:
  - NATS message consumer
  - Prompt processor
  - Inference pipeline
  """

  use Application
  require Logger

  @env Mix.env()

  # Read at runtime, not compile time: a compile-time Mix.Project.config() value can be
  # stale after a version bump, and the health reply and registry would report it.
  defp version, do: to_string(Application.spec(:bot_army_llm, :vsn))

  @impl true
  def start(_type, _args) do
    # Load configuration from Salt-deployed config file (not env vars)
    # This fixes macOS launchd environment variable pass-through limitation
    config_data = BotArmyLibraryRuntime.ConfigLoader.load_config()
    Application.put_env(:bot_army_library_runtime, :config_data, config_data)

    children =
      [
        # Database connection (optional in test when :start_repo is false — see config/test.exs)
        BotArmyLlm.Repo,

        # Circuit breaker registry for per-provider failure tracking
        {Registry, keys: :unique, name: BotArmyLlm.CircuitBreakerRegistry},
        {DynamicSupervisor, name: BotArmyLlm.CircuitBreakerSupervisor, strategy: :one_for_one},

        # Circuit breakers for each LLM provider
        {BotArmyLlm.CircuitBreaker, :ollama},
        # ollama.com cloud models (*:cloud, *-cloud) trip their own breaker: their 429s must not
        # lock the local nodes behind the same provider atom.
        {BotArmyLlm.CircuitBreaker, :ollama_cloud},
        {BotArmyLlm.CircuitBreaker, :local_ollama},
        {BotArmyLlm.CircuitBreaker, :blackbox},
        {BotArmyLlm.CircuitBreaker, :openrouter},
        {BotArmyLlm.CircuitBreaker, :handheld},
        {BotArmyLlm.CircuitBreaker, :anthropic},
        # Clef decision models (llm.decide), one breaker per where
        {BotArmyLlm.CircuitBreaker, :clef_local},
        {BotArmyLlm.CircuitBreaker, :clef_large},
        {BotArmyLlm.CircuitBreaker, :clef_cloud},

        # Note: BotArmyLibraryRuntime.NATS.Connection is started by BotArmyLibraryRuntime.Application supervisor.
        # Do not start it here - it's already managed by the runtime library.

        # Prompt storage (in-memory + Ecto persistence)
        {BotArmyLlm.PromptStore, []},

        # Conversation storage (in-memory + Ecto persistence)
        {BotArmyLlm.ConversationStore, []},

        # Vector store for RAG (pgvector embeddings)
        {BotArmyLlm.VectorStore, []},

        # Metrics collection (in-memory counters and percentiles)
        {BotArmyLlm.Metrics, []},

        # Per-host work counts (embed/rerank), flushed to llm_contributions each minute
        BotArmyLlm.Contribution,

        # Nova narrative cache (in-memory, per-task caching for story generation)
        {BotArmyLlm.Services.NarrativeCache, []},

        # Shared-library outcome tracker — records LLM inference quality
        {BotArmyLibraryLearning.OutcomeTracker,
         [repo: BotArmyLlm.Repo, name: :llm_outcome_tracker]},

        # Embedding worker pool — bounded concurrency for embed requests
        {BotArmyLlm.EmbeddingWorkerPool, []},

        # Pulse publisher (reports inference health to Synapse every 5 min)
        {BotArmyLlm.PulsePublisher, []},

        # Ollama health checker (probes nodes every 60s, drives routing decisions)
        {BotArmyLlm.OllamaHealthChecker, []},

        # Weighted round-robin across those nodes — what "ollama_node":
        # "round-robin" resolves against, so every bot shares one weighting
        {BotArmyLlm.NodeRotator, []},

        # Per-node gate — a bounded number of generations per node (2, matched to
        # ollama's own OLLAMA_NUM_PARALLEL), and a bounded wait behind them.
        # Without this, "how many fit" was a hope.
        {BotArmyLlm.NodeQueue, []},

        # A lease on a node's GPU, so a big model can be expected to still be
        # there. Routing drops a reserved node; an oversized model is refused for
        # it; a witness names an eviction that still happens (a 48-second goal
        # took 815 seconds on 2026-12-09 and nothing recorded why).
        # Its own pool, started unconditionally: `BotArmyLlm.Finch` above exists only
        # when the HTTP proxy is enabled, and a client pointed at a pool that is not
        # running raises :noproc into a rescue that reads as "the node said nothing".
        # That is how a reservation guard became blind on 2026-12-09 (0.17.3).
        {Finch, name: BotArmyLlm.NodeReservation.Finch, pools: %{default: [size: 10, count: 1]}},
        {BotArmyLlm.NodeReservation, []},

        # Local queue manager (tracks pending Ollama requests for visibility)
        {BotArmyLlm.LocalQueueManager, []},

        # Deferred chat jobs — a slow local model must not force a blocking
        # request/reply with a guessed deadline (see BotArmyLlm.JobStore)
        {BotArmyLlm.JobStore, []},

        # Veto listener — vetoes GTD remind during active LLM conversations
        {BotArmyLibraryRuntime.Intent.VetoListener,
         rules: [
           [bot: "gtd", action: "remind", custom: &BotArmyLlm.VetoRules.veto_remind_during_chat/1]
         ],
         bot_name: "llm"},
        # Intent evaluator — proactive summarization when context warrants it
        {BotArmyLlm.IntentEvaluator, []},
        # Leader/standby election for dual-node (air + mini) deployment — must
        # start before the consumer so its first on_role_change call lands
        # while the consumer is still connecting (not yet subscribed either way).
        {BotArmyLibraryRuntime.LeaderElection,
         service: "llm",
         node_name: BotArmyLibraryRuntime.ConfigLoader.get("NODE_NAME", "unknown"),
         default_role:
           parse_role(BotArmyLibraryRuntime.ConfigLoader.get("LLM_NODE_ROLE", "primary")),
         on_role_change: {BotArmyLlm.NATS.Consumer, :leader_role_changed, []}},
        # NATS message consumer (depends on BotArmyLibraryRuntime.NATS.Connection being available)
        # Not started in tests to avoid connecting to real NATS
        {BotArmyLlm.NATS.Consumer, []},

        # Engagement event consumer (stores narrative events for learning)
        # Not started in tests to avoid connecting to real NATS
        {BotArmyLlm.NATS.EngagementConsumer, []}
      ]
      |> maybe_exclude_repo()
      |> maybe_exclude_consumer()
      |> maybe_exclude_pulse_publisher()
      |> maybe_http_proxy_children()
      |> maybe_add_health_responder()
      |> maybe_add_triage_queue()

    opts = [strategy: :one_for_one, name: BotArmyLlm.Supervisor]
    {:ok, pid} = Supervisor.start_link(children, opts)

    # Setup telemetry handlers after supervisor starts (only in non-test)
    if @env != :test do
      BotArmyLlm.Telemetry.setup()
    end

    {:ok, pid}
  end

  # Skip Repo in test unless BOT_ARMY_LLM_TEST_REPO=1 (avoids Postgrex errors when DB is missing)
  # Opt-in: the triage queue only runs when :triage_enabled is set. Off means the
  # chat path is exactly what it was before triage existed.
  defp maybe_add_triage_queue(children) do
    if @env != :test and BotArmyLlm.TriageAdmission.enabled?() do
      children ++
        [
          {BotArmyLlm.TriageQueue,
           [
             slots: Application.get_env(:bot_army_llm, :triage_slots, 2),
             mode: Application.get_env(:bot_army_llm, :triage_mode, :cloud),
             auto_mode: true,
             kick: true
           ]},
          # After the queue: puts back the async jobs that were waiting when the bot last stopped.
          BotArmyLlm.JobRestorer
        ]
    else
      if @env != :test, do: Logger.info("[TriageQueue] disabled (TRIAGE_ENABLED is not true)")
      children
    end
  end

  defp maybe_add_health_responder(children) do
    if @env == :test do
      children
    else
      children ++
        [
          {BotArmyLibraryRuntime.Health.Responder,
           [bot_name: :llm, repo: BotArmyLlm.Repo, version: version()]}
        ]
    end
  end

  defp maybe_exclude_repo(children) do
    if Application.get_env(:bot_army_llm, :start_repo, true) do
      children
    else
      Enum.reject(children, &(&1 in [BotArmyLlm.Repo, BotArmyLlm.Contribution]))
    end
  end

  # Exclude Consumer + VetoListener + IntentEvaluator + LeaderElection + EngagementConsumer in tests to avoid connecting to real NATS
  defp maybe_exclude_consumer(children) do
    if @env == :test do
      Enum.reject(children, fn
        {BotArmyLlm.NATS.Consumer, []} -> true
        {BotArmyLlm.NATS.EngagementConsumer, []} -> true
        {BotArmyLibraryRuntime.Intent.VetoListener, _} -> true
        {BotArmyLlm.IntentEvaluator, []} -> true
        {BotArmyLibraryRuntime.LeaderElection, _} -> true
        _ -> false
      end)
    else
      children
    end
  end

  # Exclude PulsePublisher in tests to avoid connecting to real NATS
  defp maybe_exclude_pulse_publisher(children) do
    if @env == :test do
      Enum.reject(children, fn
        {BotArmyLlm.PulsePublisher, []} -> true
        _ -> false
      end)
    else
      children
    end
  end

  defp maybe_http_proxy_children(children) do
    cfg = Application.get_env(:bot_army_llm, :http_proxy, [])

    if Keyword.get(cfg, :enabled, false) do
      port = Keyword.fetch!(cfg, :port)
      ip = Keyword.get(cfg, :ip, {0, 0, 0, 0})

      finch =
        {Finch,
         name: BotArmyLlm.Finch,
         pools: %{
           "https://api.anthropic.com" => [size: 30, count: 1],
           default: [size: 50, count: 1]
         }}

      bandit =
        {Bandit, plug: BotArmyLlm.Http.Router, scheme: :http, port: port, ip: ip}

      children ++ [finch, bandit]
    else
      children
    end
  end

  defp parse_role("standby"), do: :standby
  defp parse_role("primary"), do: :primary
  defp parse_role(_), do: :primary
end
