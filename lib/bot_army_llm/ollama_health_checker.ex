defmodule BotArmyLlm.OllamaHealthChecker do
  @moduledoc """
  Background GenServer that probes configured Ollama nodes every 60 seconds.

  Uses a cheap probe request ("1+1=") with gemma3:1b to measure response latency.
  Nodes exceeding the degraded latency threshold are marked unhealthy.
  Prometheus memory pressure is checked as a secondary signal.

  ## Busy is not broken

  The probe is a generation like any other, so it queues behind the node's real
  slots. On a loaded machine it can lose the race to its own timeout — and until
  2026-11-30 that marked the node unhealthy, which turned a busy machine into
  `no_providers_available` in 0 ms for callers holding a ten-minute budget.

  A probe that times out is now read together with `BotArmyLlm.NodeQueue`: with a
  slot held or a request waiting, the node stays **healthy but busy** (it can take
  the turn, and is ranked behind any idle node), and a caller who named it is still
  served. A refused connection stays unhealthy whatever the queue says — a daemon
  that is gone is not a daemon that is working. A timeout with an empty queue is
  also still unhealthy: that is a runner wedged with nobody using it, and
  `make restart-ollama-mini` is the fix, not a longer wait.

  ## Routing
  - best_ollama_node/1 returns the lowest-latency healthy node for the given
    complexity, considering only nodes that are not `explicit_only`
  - best_ollama_node/2 targets one named node, ignoring latency and
    `explicit_only`. Returns {:error, {:unknown_node | :node_not_configured |
    :node_disabled | :node_unhealthy, name}} when it cannot serve

  ## Explicit-only nodes
  Mini holds models air does not (baytout3/qwen3.5-uncensored:27B). It is
  `explicit_only` by default: latency selection must never route general traffic
  to a node whose warm-up is a 17.7 GB load on the operator's machine. Callers
  ask for it by name:

      call_provider(:ollama, text, complexity,
        model: "baytout3/qwen3.5-uncensored:27B", ollama_node: "mini")

  Set OLLAMA_MINI_EXPLICIT_ONLY=false to fold mini back into latency selection.

  ## Env vars
    OLLAMA_URL              - Air node Ollama URL (fallback: OLLAMA_BASE_URL; default: http://localhost:11434)
    OLLAMA_MINI_URL         - Mini node Ollama URL (empty = not configured)
    OLLAMA_MINI_EXPLICIT_ONLY - Mini is only used when named (default: true)
    OLLAMA_MINI_MODEL       - Default model for the mini node (empty = complexity tiers)
    OLLAMA_PROBE_MODEL      - Model for health probes (default: gemma3:1b)
    OLLAMA_MINI_PROBE_MODEL - Probe model for the mini node (default: OLLAMA_PROBE_MODEL)
    OLLAMA_MODEL_LIGHT      - Model for light tasks (default: ministral-3:3b)
    OLLAMA_MODEL_MEDIUM     - Model for medium tasks (default: ministral-3:8b)
    OLLAMA_MODEL_UNCENSORED - Model that serves the :uncensored type (default: none)
    OLLAMA_URLS             - Comma-separated names for the air node, in failover order
    OLLAMA_MINI_URLS        - Comma-separated names for the mini node, in failover order
                              No default on purpose: the type means "will not
                              refuse", which cannot be guessed. Empty makes it
                              fail closed rather than answer with a refusal.
    OLLAMA_DEGRADED_LATENCY_MS - Latency threshold for healthy status (default: 8000)
  """

  use GenServer
  require Logger

  @probe_interval_ms 60_000
  # A probe answers one token ("1+1=") — a liveness check, not a benchmark. The
  # healthy threshold is already 8 s (OLLAMA_DEGRADED_LATENCY_MS), so waiting
  # minutes for a reply can only ever produce "unhealthy", while holding the
  # checker's lock the whole time. Bounded so one wedged node (a 27B model loading,
  # a stalled Tailscale link) cannot starve a whole cycle.
  @probe_timeout_ms_default 15_000
  # How long a routing lookup waits for the checker. Short on purpose: a lookup
  # that has to wait is a lookup that is already broken, and the caller is a live
  # LLM request. Tunable so it can be tested without sleeping it out.
  @call_timeout_ms_default 5_000
  @prometheus_url "http://localhost:30090"

  # Public API

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Returns the best Ollama URL + model for a given complexity level, using only
  nodes eligible for implicit latency-based routing.
  Returns {:ok, {url, model}} | {:error, :no_healthy_nodes}
  """
  @spec best_ollama_node(BotArmyLlm.ModelType.all() | atom()) ::
          {:ok, {String.t(), String.t()}} | {:error, atom() | tuple()}
  def best_ollama_node(complexity), do: best_ollama_node(complexity, nil)

  @doc """
  Returns the URL + model for one named node ("air", "mini", ...), bypassing
  latency ordering and the explicit-only filter. nil / "" / "auto" behave like
  best_ollama_node/1.

  Never raises: a busy or wedged checker yields an honest
  `{:error, :health_checker_busy}` rather than taking the caller down. For
  `:uncensored` that is also the fail-closed outcome — no local model, no answer,
  and emphatically no cloud fallback.
  """
  @spec best_ollama_node(BotArmyLlm.ModelType.all() | atom(), atom() | String.t() | nil) ::
          {:ok, {String.t(), String.t()}} | {:error, term()}
  def best_ollama_node(complexity, node_name) do
    case Process.whereis(__MODULE__) do
      nil ->
        {:error, :health_checker_not_running}

      _pid ->
        try do
          GenServer.call(
            __MODULE__,
            {:best_node, complexity, node_name},
            call_timeout_ms()
          )
        catch
          :exit, {:timeout, _} -> {:error, :health_checker_busy}
          :exit, reason -> {:error, {:health_checker_down, reason}}
        end
    end
  end

  defp call_timeout_ms do
    BotArmyLibraryRuntime.ConfigLoader.get(
      "OLLAMA_HEALTH_CALL_TIMEOUT_MS",
      to_string(@call_timeout_ms_default)
    )
    |> parse_positive_int(@call_timeout_ms_default)
  end

  @doc "Returns current health status of all configured nodes."
  def node_status do
    GenServer.call(__MODULE__, :node_status)
  end

  @url_owners_key {__MODULE__, :url_owners}

  @doc """
  The node that answers on `url`, as published by the last probe.

  A node is configured with more than one name (tailnet, LAN, loopback) and the
  probe settles on whichever works, so the URL a call lands on is not a stable
  identity — the machine is. Callers that must count work per *machine* rather
  than per name (`BotArmyLlm.NodeQueue`) ask this instead. `nil` means "no node
  claims this URL", which is not the same as "no such node".
  """
  @spec owner_of_url(String.t()) :: atom() | nil
  def owner_of_url(url) when is_binary(url) do
    :persistent_term.get(@url_owners_key, %{})
    |> Map.get(url)
  end

  @doc """
  Publishes the URL -> node mapping. Called after every probe, and the whole
  contract of `owner_of_url/1` — so it is public, because a caller with no probes
  to run (a test) has to be able to establish the same state. An empty map
  withdraws every claim.
  """
  @spec publish_url_owners(%{atom() => map()}) :: :ok
  def publish_url_owners(nodes) when is_map(nodes) do
    owners =
      for {name, node} <- nodes,
          url <- [Map.get(node, :url) | Map.get(node, :urls, [])],
          is_binary(url),
          into: %{},
          do: {url, name}

    :persistent_term.put(@url_owners_key, owners)
  end

  @doc """
  Returns true if all enabled nodes have acceptable CPU and memory load.
  When metrics are unavailable (Prometheus unreachable), treats as acceptable (fail-open).
  """
  @spec load_acceptable?() :: boolean()
  def load_acceptable? do
    GenServer.call(__MODULE__, :load_acceptable?)
  end

  # GenServer callbacks

  @impl true
  def init(_opts) do
    state = build_initial_state()
    # Run initial probe synchronously to avoid race where LLM client queries before first probe
    initial_state = probe_all_nodes(state)
    # The gate keys slots by node, not URL, and learns which URL belongs to which
    # node from here — so publish before anything can ask.
    publish_url_owners(initial_state.nodes)
    # Schedule subsequent probes asynchronously
    Process.send_after(self(), :probe, @probe_interval_ms)
    {:ok, initial_state}
  end

  @impl true
  def handle_info(:probe, %{probe_in_flight: true} = state) do
    # A probe that outlives its interval must not stack up. The in-flight result
    # still lands; this tick is simply skipped.
    Logger.debug("Ollama probe still in flight; skipping this cycle")
    Process.send_after(self(), :probe, @probe_interval_ms)
    {:noreply, state}
  end

  def handle_info(:probe, state) do
    start_probe(state)
    Process.send_after(self(), :probe, @probe_interval_ms)
    {:noreply, %{state | probe_in_flight: true}}
  end

  def handle_info({:probe_result, probed}, state) do
    publish_url_owners(probed.nodes)
    {:noreply, %{state | nodes: probed.nodes, probe_in_flight: false}}
  end

  @impl true
  def handle_call({:best_node, complexity}, from, state),
    do: handle_call({:best_node, complexity, nil}, from, state)

  @impl true
  def handle_call({:best_node, complexity, node_name}, _from, state) do
    result =
      case normalize_node_name(node_name) do
        :implicit ->
          state.nodes
          |> Enum.filter(fn {_name, node} -> implicit_candidate?(node) end)
          |> Enum.sort_by(fn {_name, node} -> latency_rank(node) end)
          |> case do
            [{_name, node} | _] -> {:ok, {node.url, node_model(node, complexity)}}
            [] -> {:error, :no_healthy_nodes}
          end

        name ->
          explicit_node_result(state.nodes, name, complexity)
      end

    {:reply, blank_model_error(result, complexity), state}
  end

  @impl true
  def handle_call(:node_status, _from, state) do
    status =
      Enum.map(state.nodes, fn {name, node} ->
        %{
          name: name,
          url: node.url,
          urls: Map.get(node, :urls, []),
          latency_ms: node.latency_ms,
          healthy: node.healthy,
          last_probe_at: node.last_probe_at,
          memory_pressure: node.memory_pressure,
          explicit_only: Map.get(node, :explicit_only, false),
          default_model: Map.get(node, :default_model)
        }
      end)

    {:reply, status, state}
  end

  @impl true
  def handle_call(:load_acceptable?, _from, state) do
    mem_threshold =
      BotArmyLibraryRuntime.ConfigLoader.get("OLLAMA_HIGH_MEMORY_THRESHOLD", "0.80")
      |> String.to_float()

    cpu_threshold =
      BotArmyLibraryRuntime.ConfigLoader.get("OLLAMA_HIGH_CPU_THRESHOLD", "0.80")
      |> String.to_float()

    acceptable =
      state.nodes
      |> Enum.filter(fn {_name, node} -> node.enabled end)
      |> Enum.all?(fn {_name, node} ->
        mem_ok = node.memory_pressure == nil or node.memory_pressure < mem_threshold
        cpu_ok = node.cpu_load == nil or node.cpu_load < cpu_threshold
        mem_ok and cpu_ok
      end)

    {:reply, acceptable, state}
  end

  # Private

  defp build_initial_state do
    air_primary =
      BotArmyLibraryRuntime.ConfigLoader.get(
        "OLLAMA_URL",
        BotArmyLibraryRuntime.ConfigLoader.get("OLLAMA_BASE_URL", "http://127.0.0.1:11434")
      )

    mini_primary = BotArmyLibraryRuntime.ConfigLoader.get("OLLAMA_MINI_URL", "")

    %{
      nodes: %{
        air: %{
          # P10 (2026-09-06, Docker fleet test): the starter ships the generic
          # OLLAMA_BASE_URL (http://ollama:11434) while this bot historically
          # reads OLLAMA_URL — the mismatch left all LLM routing pointed at
          # localhost:11434 (refused). Accept either dialect.
          url: air_primary,
          # Every name this node answers on, tried in order on each probe. A node
          # is reachable by more than one name in practice: a tailnet address
          # works wherever the tailnet is up, while a `.local` mDNS name or a LAN
          # IP works when the machines share a network and the tailnet is down.
          # See node_urls/2.
          urls:
            node_urls(BotArmyLibraryRuntime.ConfigLoader.get("OLLAMA_URLS", ""), [air_primary]),
          latency_ms: nil,
          last_probe_at: nil,
          healthy: false,
          busy: false,
          memory_pressure: nil,
          cpu_load: nil,
          enabled: true,
          # Air is the default host — implicit latency routing may use it.
          explicit_only: false,
          default_model: nil,
          probe_model: nil
        },
        mini: %{
          url: mini_primary,
          urls:
            node_urls(
              BotArmyLibraryRuntime.ConfigLoader.get("OLLAMA_MINI_URLS", ""),
              [mini_primary]
            ),
          latency_ms: nil,
          last_probe_at: nil,
          healthy: false,
          busy: false,
          memory_pressure: nil,
          cpu_load: nil,
          enabled: true,
          # Mini is only reachable on purpose: general traffic must not be
          # pulled onto the 27B model by a latency win.
          explicit_only:
            BotArmyLibraryRuntime.ConfigLoader.get("OLLAMA_MINI_EXPLICIT_ONLY", "true")
            |> parse_bool(true),
          default_model: nilify(BotArmyLibraryRuntime.ConfigLoader.get("OLLAMA_MINI_MODEL", "")),
          probe_model:
            nilify(BotArmyLibraryRuntime.ConfigLoader.get("OLLAMA_MINI_PROBE_MODEL", ""))
        }
      },
      probe_model: BotArmyLibraryRuntime.ConfigLoader.get("OLLAMA_PROBE_MODEL", "gemma3:1b"),
      probe_timeout_ms:
        BotArmyLibraryRuntime.ConfigLoader.get(
          "OLLAMA_PROBE_TIMEOUT_MS",
          to_string(@probe_timeout_ms_default)
        )
        |> parse_positive_int(@probe_timeout_ms_default),
      # Set while a probe cycle is running off the call path (see start_probe/1).
      probe_in_flight: false,
      degraded_latency_ms:
        BotArmyLibraryRuntime.ConfigLoader.get("OLLAMA_DEGRADED_LATENCY_MS", "8000")
        |> String.to_integer()
    }
  end

  # Probes run OFF the call path. A probe is an HTTP round trip with a timeout of
  # its own: run inside the GenServer it holds the lock, and every
  # best_ollama_node/2 call (default 5 s) queues behind it and crashes its caller.
  # A slow node must make ROUTING return "no healthy node", never make routing
  # stop answering.
  defp start_probe(state) do
    parent = self()

    spawn(fn ->
      result =
        try do
          probe_all_nodes(state)
        rescue
          error ->
            Logger.error("Ollama probe cycle failed: #{inspect(error)}")
            state
        end

      send(parent, {:probe_result, result})
    end)
  end

  defp probe_all_nodes(state) do
    nodes =
      Map.new(state.nodes, fn {name, node} ->
        # A node that does not carry the cluster's probe model (mini has no
        # gemma3:1b) would otherwise pull it on first probe.
        probe_model = Map.get(node, :probe_model) || state.probe_model

        updated =
          probe_node(name, node, probe_model, state.degraded_latency_ms, state.probe_timeout_ms)

        {name, updated}
      end)

    %{state | nodes: nodes}
  end

  defp probe_node(_name, node, _probe_model, _degraded_latency_ms, _timeout_ms)
       when node.urls == [] do
    node |> Map.put(:healthy, false) |> Map.put(:busy, false) |> Map.put(:latency_ms, nil)
  end

  defp probe_node(name, node, probe_model, degraded_latency_ms, timeout_ms) do
    node = Map.put_new(node, :urls, List.wrap(Map.get(node, :url)))
    probe_urls(name, node, node.urls, probe_model, degraded_latency_ms, timeout_ms)
  end

  # Try each name this node may answer on, in order, and keep the one that worked
  # as the node's live URL: a node that moved networks heals within one probe
  # cycle instead of needing a config edit and a restart, and a node whose every
  # name fails is honestly unhealthy rather than routed to.
  defp probe_urls(name, node, [url | rest], probe_model, degraded_latency_ms, timeout_ms) do
    start = System.monotonic_time(:millisecond)

    # Whether the machine was already at work when this probe was *sent*. The probe
    # queues behind those slots, so a 15 s timeout can fire after the last real turn
    # finished — measured 2026-11-30 11:55:02 on air: two 2b turns saturated both
    # slots, the probe queued, the turns ended, the probe timed out into an empty
    # queue, and air was demoted for a minute (the next light turn went to mini).
    # The evidence of load is what was true when the probe was sent, not when it
    # gave up.
    busy_at_start = queue_busy?(name)

    case send_probe(url, probe_model, timeout_ms) do
      :ok ->
        latency = System.monotonic_time(:millisecond) - start
        memory_pressure = check_memory_pressure(name)
        cpu_load = check_cpu_load(url)
        # A probe slower than the threshold is a loaded machine, not a sick one, when
        # the queue says the load is ours — the same rule as the timeout branch below.
        # Without it the degraded-latency path re-creates the bug at 8 s instead of 15.
        busy = latency >= degraded_latency_ms and (busy_at_start or queue_busy?(name))
        healthy = latency < degraded_latency_ms or busy

        cond do
          busy ->
            Logger.info(
              "Ollama node #{name}: probe took #{latency}ms with work in the queue — busy, not unhealthy"
            )

          not healthy ->
            Logger.warning(
              "Ollama node #{name} probe latency #{latency}ms exceeds #{degraded_latency_ms}ms threshold"
            )

          true ->
            :ok
        end

        if url != node.url do
          Logger.info(
            "Ollama node #{name}: #{node.url} did not answer, using #{url} from its name list"
          )
        end

        Logger.debug(
          "Ollama node #{name} probe ok: #{latency}ms, memory=#{inspect(memory_pressure)}, cpu_load=#{inspect(cpu_load)}"
        )

        %{
          node
          | url: url,
            latency_ms: latency,
            healthy: healthy,
            busy: busy,
            last_probe_at: DateTime.utc_now(),
            memory_pressure: memory_pressure,
            cpu_load: cpu_load
        }

      {:error, reason} ->
        Logger.warning("Ollama node #{name} at #{url} probe failed: #{inspect(reason)}")

        case rest do
          [] ->
            busy? = busy_rather_than_broken?(name, reason, busy_at_start)

            if busy? do
              Logger.info(
                "Ollama node #{name}: probe timed out with work in the queue — busy, not unhealthy"
              )
            end

            node
            |> Map.put(:latency_ms, nil)
            |> Map.put(:healthy, busy?)
            |> Map.put(:busy, busy?)
            |> Map.put(:last_probe_at, DateTime.utc_now())

          _ ->
            probe_urls(name, node, rest, probe_model, degraded_latency_ms, timeout_ms)
        end
    end
  end

  # A probe that times out is not evidence of a broken daemon when the queue says
  # somebody is using the machine. The probe is a generation like any other and
  # waits behind the node's real slots (ollama holds `OLLAMA_NUM_PARALLEL` of
  # them), so on a loaded node it can lose the race to its own 15 s timeout — at
  # which point marking the node unhealthy turns "busy" into "there are no
  # providers", in 0 ms, for every caller, while each of them still had minutes
  # of budget to wait (`max_wait_ms`).
  #
  # A refused connection is a different fact and stays unhealthy: the daemon is
  # not there, no queue can explain it, and the work it claims to hold is already
  # dead (its caller will time out and release the slot).
  @queueing_failures [:timeout, :checkout, :connect_timeout]

  defp busy_rather_than_broken?(name, reason, busy_at_start) do
    queueing_failure?(reason) and (busy_at_start or queue_busy?(name))
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  defp queueing_failure?(%HTTPoison.Error{reason: reason}), do: queueing_failure?(reason)
  defp queueing_failure?({:timeout, _}), do: true
  defp queueing_failure?(reason), do: reason in @queueing_failures

  # The queue is a sibling process; a bot whose guard is missing must still probe.
  defp queue_busy?(name) do
    BotArmyLlm.NodeQueue.busy?(name)
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  # Ordered names for one node: `OLLAMA_URLS` / `OLLAMA_MINI_URLS` (comma
  # separated) win when set, otherwise the single historical URL is the only name.
  # Order is the failover order — the first name that answers becomes the live URL
  # (see probe_urls/6).
  @doc """
  The ordered names a node may answer on. Public so the failover contract is
  testable without a network: a node is reachable by more than one name in
  practice — a tailnet address works wherever the tailnet is up, a `.local` mDNS
  name or a LAN IP works when the machines share a network and the tailnet is
  down — and the order of that list is the order the probe tries.

  `configured` is the comma-separated env value ("" when unset); `defaults` is the
  node's historical single URL.
  """
  @spec node_urls(String.t() | nil, [String.t()]) :: [String.t()]
  def node_urls(configured, defaults) do
    configured_urls =
      configured
      |> to_string()
      |> String.split(",")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    (configured_urls ++ defaults)
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.uniq()
  end

  defp send_probe(url, model, timeout_ms) do
    endpoint = "#{url}/api/chat"
    headers = [{"Content-Type", "application/json"}]

    payload =
      Jason.encode!(%{
        "model" => model,
        "messages" => [%{"role" => "user", "content" => "1+1="}],
        "stream" => false
      })

    case HTTPoison.post(endpoint, payload, headers,
           recv_timeout: timeout_ms,
           timeout: timeout_ms
         ) do
      {:ok, %HTTPoison.Response{status_code: 200}} -> :ok
      {:ok, %HTTPoison.Response{status_code: status}} -> {:error, {:http_error, status}}
      {:error, reason} -> {:error, reason}
    end
  rescue
    _ -> {:error, :probe_failed}
  end

  # Query Prometheus for node memory pressure (secondary signal, best-effort)
  defp check_memory_pressure(_node_name) do
    # node_exporter exposes node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes
    # On macOS these may be named differently; treat as informational only
    query = "1 - (node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes)"
    url = "#{@prometheus_url}/api/v1/query?query=#{URI.encode(query)}"

    case HTTPoison.get(url, [], recv_timeout: 3_000, timeout: 3_000) do
      {:ok, %HTTPoison.Response{status_code: 200, body: body}} ->
        case Jason.decode(body) do
          {:ok, %{"data" => %{"result" => [%{"value" => [_, value]} | _]}}} ->
            {pressure, _} = Float.parse(value)
            pressure

          _ ->
            nil
        end

      _ ->
        nil
    end
  rescue
    _ -> nil
  end

  # Query Prometheus for node CPU load (normalized by logical processors)
  defp check_cpu_load(_node_url) do
    prometheus_url = BotArmyLlm.Config.get("PROMETHEUS_URL", @prometheus_url)
    url = "#{prometheus_url}/api/v1/query?query=#{URI.encode("node_load1")}"
    cpu_count = max(:erlang.system_info(:logical_processors), 1)

    case HTTPoison.get(url, [], recv_timeout: 2_000, connect_timeout: 1_000) do
      {:ok, %HTTPoison.Response{status_code: 200, body: body}} ->
        case Jason.decode(body) do
          {:ok, %{"data" => %{"result" => [%{"value" => [_, val]} | _]}}} ->
            {load, _} = Float.parse(val)
            load / cpu_count

          _ ->
            nil
        end

      _ ->
        nil
    end
  rescue
    _ -> nil
  end

  @doc """
  The model this node-agnostic config names for a complexity: what a request with no model of
  its own is served by. Used to tell, before the call, whether the request is a cloud one.
  """
  @spec configured_model(atom()) :: String.t()
  def configured_model(complexity) when complexity in [:light, :medium, :heavy, :uncensored],
    do: local_model_for(complexity)

  def configured_model(_complexity), do: ""

  defp local_model_for(:light),
    do: BotArmyLibraryRuntime.ConfigLoader.get("OLLAMA_MODEL_LIGHT", "ministral-3:3b")

  defp local_model_for(:medium),
    do: BotArmyLibraryRuntime.ConfigLoader.get("OLLAMA_MODEL_MEDIUM", "ministral-3:8b")

  defp local_model_for(:heavy),
    do: BotArmyLibraryRuntime.ConfigLoader.get("OLLAMA_MODEL_HEAVY", "ministral-3:8b")

  # The uncensored family has NO default on purpose. Every other tier can fall
  # back to something reasonable, but "a model that will not refuse" cannot be
  # guessed: substituting a smaller censored model answers the request with a
  # refusal, which looks like a content problem rather than a config one. An
  # empty value makes the type fail closed (see blank_model_error/2) and the
  # pillar names it: llm:ollama:models:uncensored.
  defp local_model_for(:uncensored),
    do: BotArmyLibraryRuntime.ConfigLoader.get("OLLAMA_MODEL_UNCENSORED", "")

  # Routing helpers

  defp normalize_node_name(nil), do: :implicit
  defp normalize_node_name(name) when is_atom(name), do: Atom.to_string(name)

  defp normalize_node_name(name) when is_binary(name) do
    case name |> String.trim() |> String.downcase() do
      "" -> :implicit
      "auto" -> :implicit
      other -> other
    end
  end

  defp normalize_node_name(_other), do: :implicit

  defp implicit_candidate?(node) do
    Map.get(node, :enabled, true) and not Map.get(node, :explicit_only, false) and
      node_healthy?(node)
  end

  defp node_healthy?(node), do: node.healthy == true and node.url not in [nil, ""]

  # A busy node is healthy but not attractive: it can take a turn, and will, but
  # only after the idle machine has been offered it. Without this penalty the
  # lowest `latency_ms` wins and a busy node reports nil (0), so "busy" would have
  # out-ranked "idle" — routing straight into the queue it was trying to avoid.
  defp latency_rank(node) do
    memory = if (node.memory_pressure || 0) > 0.7, do: 5_000, else: 0
    busy = if Map.get(node, :busy, false), do: 60_000, else: 0
    (node.latency_ms || 0) + memory + busy
  end

  defp explicit_node_result(nodes, wanted, complexity) do
    case find_node(nodes, wanted) do
      :error ->
        {:error, {:unknown_node, wanted}}

      {:ok, node} ->
        cond do
          node.url in [nil, ""] -> {:error, {:node_not_configured, wanted}}
          Map.get(node, :enabled, true) == false -> {:error, {:node_disabled, wanted}}
          not node_healthy?(node) -> {:error, {:node_unhealthy, wanted}}
          true -> {:ok, {node.url, node_model(node, complexity)}}
        end
    end
  end

  defp find_node(nodes, wanted) do
    Enum.find_value(nodes, :error, fn {name, node} ->
      if Atom.to_string(name) == wanted, do: {:ok, node}
    end)
  end

  # An explicitly named node may carry its own model — a 27B is not a tier.
  defp node_model(node, complexity) do
    case Map.get(node, :default_model) do
      model when is_binary(model) and model != "" -> model
      _ -> local_model_for(complexity)
    end
  end

  # A node that resolved to an empty model name is not a usable answer: the
  # caller would post an empty "model" to Ollama and get a 400 whose text says
  # nothing about the missing env var. Name the missing setting instead.
  defp blank_model_error({:ok, {url, model}}, complexity) do
    case nilify(model) do
      nil -> {:error, {:model_not_configured, complexity}}
      _ -> {:ok, {url, model}}
    end
  end

  defp blank_model_error(other, _complexity), do: other

  defp parse_bool(value, _default) when is_boolean(value), do: value

  defp parse_bool(value, default) when is_binary(value) do
    case value |> String.trim() |> String.downcase() do
      "true" -> true
      "1" -> true
      "yes" -> true
      "false" -> false
      "0" -> false
      "no" -> false
      _ -> default
    end
  end

  defp parse_bool(_value, default), do: default

  # An env typo must not stop the bot from booting: fall back and say so.
  defp parse_positive_int(value, default) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {int, ""} when int > 0 -> int
      _ -> fallback_int(value, default)
    end
  end

  defp parse_positive_int(value, default), do: fallback_int(value, default)

  defp fallback_int(value, default) do
    Logger.warning("Ignoring unusable integer config value #{inspect(value)}; using #{default}")
    default
  end

  defp nilify(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      other -> other
    end
  end

  defp nilify(_value), do: nil
end
