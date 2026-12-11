defmodule BotArmyLlm.Metrics do
  @moduledoc """
  In-memory metrics collection and telemetry event handling.

  Collects performance data about LLM operations:
  - Request counts by event type
  - Error counts by type
  - Provider call counts
  - Latency percentiles
  - RAG operations
  """

  use GenServer
  require Logger

  # API

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Record an outgoing request"
  def record_request(event_type) when is_binary(event_type) do
    GenServer.cast(__MODULE__, {:record_request, event_type})
  end

  @doc "Record an error"
  def record_error(event_type, error_type) when is_binary(event_type) and is_binary(error_type) do
    GenServer.cast(__MODULE__, {:record_error, event_type, error_type})
  end

  @doc "Record a provider call with latency, tokens, and cost"
  def record_provider_call(provider, latency_ms)
      when is_binary(provider) and is_integer(latency_ms) do
    GenServer.cast(__MODULE__, {:record_provider_call, provider, latency_ms})
  end

  @doc "Record tokens and cost for a provider request"
  def record_tokens_and_cost(provider, model, tokens_input, tokens_output, cost_usd)
      when is_binary(provider) and (is_binary(model) or is_nil(model)) and
             is_integer(tokens_input) and is_integer(tokens_output) and
             (is_number(cost_usd) or is_nil(cost_usd)) do
    GenServer.cast(
      __MODULE__,
      {:record_tokens_and_cost, provider, model, tokens_input, tokens_output, cost_usd}
    )
  end

  @doc "Record a provider fallback event"
  def record_provider_fallback do
    GenServer.cast(__MODULE__, :record_provider_fallback)
  end

  @doc "Record RAG index operation"
  def record_rag_index do
    GenServer.cast(__MODULE__, :record_rag_index)
  end

  @doc "Record RAG search operation"
  def record_rag_search do
    GenServer.cast(__MODULE__, :record_rag_search)
  end

  @doc "Record lane-level request count"
  def record_lane_request(lane) when is_binary(lane) do
    GenServer.cast(__MODULE__, {:record_lane_request, lane})
  end

  @doc "Record lane-level latency sample (ms)"
  def record_lane_latency(lane, latency_ms) when is_binary(lane) and is_integer(latency_ms) do
    GenServer.cast(__MODULE__, {:record_lane_latency, lane, latency_ms})
  end

  @doc "Record intent-type request count"
  def record_intent_request(intent) when is_binary(intent) do
    GenServer.cast(__MODULE__, {:record_intent_request, intent})
  end

  @doc "Record intent-type latency sample (ms)"
  def record_intent_latency(intent, latency_ms)
      when is_binary(intent) and is_integer(latency_ms) do
    GenServer.cast(__MODULE__, {:record_intent_latency, intent, latency_ms})
  end

  @doc "Record LLM unavailability event (when request couldn't be processed)"
  def record_unavailability(tenant_id, reason, provider \\ nil) when is_binary(reason) do
    # Async publish to SRE bot for persistence
    spawn(fn ->
      try do
        # Runtime publisher owns publish(subject, payload) — the bot-local
        # BotArmyLlm.NATS.Publisher only has publish/1 (event maps), so the
        # old alias raised UndefinedFunctionError (publish/2) and the event
        # was silently dropped in the rescue. Same contract class as the
        # 2026-09-03 gtd phantom-remote-call incident.
        alias BotArmyLibraryRuntime.NATS.Publisher

        Publisher.publish("sre.metrics.llm_unavailability", %{
          "tenant_id" => tenant_id,
          "reason" => reason,
          "provider" => provider,
          "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601()
        })
      rescue
        e -> Logger.error("Failed to publish unavailability event: #{inspect(e)}")
      end
    end)
  end

  @doc "Get current metrics summary"
  def get_summary do
    GenServer.call(__MODULE__, :get_summary)
  end

  @doc "Reset all metrics (for testing)"
  def reset do
    GenServer.cast(__MODULE__, :reset)
  end

  # Callbacks

  @impl true
  def init(_opts) do
    Logger.info("Starting Metrics collector")

    state = %{
      requests: %{},
      errors: %{},
      provider_calls: %{},
      provider_errors: %{},
      provider_fallbacks: 0,
      latencies: %{},
      lane_requests: %{},
      lane_latencies: %{},
      intent_requests: %{},
      intent_latencies: %{},
      provider_tokens_input: %{},
      provider_tokens_output: %{},
      provider_costs: %{},
      rag_indexed: 0,
      rag_searched: 0,
      started_at: DateTime.utc_now()
    }

    {:ok, state}
  end

  @impl true
  def handle_cast({:record_request, event_type}, state) do
    requests = Map.update(state.requests, event_type, 1, &(&1 + 1))
    {:noreply, %{state | requests: requests}}
  end

  def handle_cast({:record_error, event_type, error_type}, state) do
    errors = state.errors
    event_errors = Map.get(errors, event_type, %{})
    updated_event_errors = Map.update(event_errors, error_type, 1, &(&1 + 1))
    updated_errors = Map.put(errors, event_type, updated_event_errors)

    {:noreply, %{state | errors: updated_errors}}
  end

  def handle_cast({:record_provider_call, provider, latency_ms}, state) do
    provider_calls = Map.update(state.provider_calls, provider, 1, &(&1 + 1))

    latencies = state.latencies
    provider_latencies = Map.get(latencies, provider, [])

    # Keep last 1000 latencies per provider
    updated_latencies = Enum.take([latency_ms | provider_latencies], 1000)
    updated_latencies_map = Map.put(latencies, provider, updated_latencies)

    {:noreply,
     %{
       state
       | provider_calls: provider_calls,
         latencies: updated_latencies_map
     }}
  end

  def handle_cast(:record_provider_fallback, state) do
    {:noreply, %{state | provider_fallbacks: state.provider_fallbacks + 1}}
  end

  def handle_cast(:record_rag_index, state) do
    {:noreply, %{state | rag_indexed: state.rag_indexed + 1}}
  end

  def handle_cast(:record_rag_search, state) do
    {:noreply, %{state | rag_searched: state.rag_searched + 1}}
  end

  def handle_cast(
        {:record_tokens_and_cost, provider, model, tokens_in, tokens_out, cost_usd},
        state
      ) do
    # Track cumulative tokens per provider
    tokens_in_map =
      Map.update(state.provider_tokens_input, provider, tokens_in, &(&1 + tokens_in))

    tokens_out_map =
      Map.update(state.provider_tokens_output, provider, tokens_out, &(&1 + tokens_out))

    # Track cumulative cost per provider
    costs_map =
      if is_nil(cost_usd) do
        state.provider_costs
      else
        Map.update(state.provider_costs, provider, Decimal.new(cost_usd), fn existing ->
          Decimal.add(existing, Decimal.new(cost_usd))
        end)
      end

    {:noreply,
     %{
       state
       | provider_tokens_input: tokens_in_map,
         provider_tokens_output: tokens_out_map,
         provider_costs: costs_map
     }}
  end

  def handle_cast({:record_lane_request, lane}, state) do
    lane_requests = Map.update(state.lane_requests, lane, 1, &(&1 + 1))
    {:noreply, %{state | lane_requests: lane_requests}}
  end

  def handle_cast({:record_lane_latency, lane, latency_ms}, state) do
    lane_latencies = state.lane_latencies
    samples = Map.get(lane_latencies, lane, [])

    # Keep last 1000 latency samples per lane.
    updated_samples = Enum.take([latency_ms | samples], 1000)
    updated_lane_latencies = Map.put(lane_latencies, lane, updated_samples)

    {:noreply, %{state | lane_latencies: updated_lane_latencies}}
  end

  def handle_cast({:record_intent_request, intent}, state) do
    intent_requests = Map.update(state.intent_requests, intent, 1, &(&1 + 1))
    {:noreply, %{state | intent_requests: intent_requests}}
  end

  def handle_cast({:record_intent_latency, intent, latency_ms}, state) do
    intent_latencies = state.intent_latencies
    samples = Map.get(intent_latencies, intent, [])

    # Keep last 1000 latency samples per intent.
    updated_samples = Enum.take([latency_ms | samples], 1000)
    updated_intent_latencies = Map.put(intent_latencies, intent, updated_samples)

    {:noreply, %{state | intent_latencies: updated_intent_latencies}}
  end

  def handle_cast(:reset, _state) do
    new_state = %{
      requests: %{},
      errors: %{},
      provider_calls: %{},
      provider_errors: %{},
      provider_fallbacks: 0,
      latencies: %{},
      lane_requests: %{},
      lane_latencies: %{},
      intent_requests: %{},
      intent_latencies: %{},
      provider_tokens_input: %{},
      provider_tokens_output: %{},
      provider_costs: %{},
      rag_indexed: 0,
      rag_searched: 0,
      started_at: DateTime.utc_now()
    }

    {:noreply, new_state}
  end

  @impl true
  def handle_call(:get_summary, _from, state) do
    summary = build_summary(state)
    {:reply, summary, state}
  end

  # Private functions

  defp build_summary(state) do
    uptime_seconds = DateTime.diff(DateTime.utc_now(), state.started_at)

    %{
      uptime_seconds: uptime_seconds,
      # The breaker's own numbers. A client that prints a failover threshold has to read
      # it from here (`CircuitBreaker.policy/0`), because this is the process that opens.
      circuit_policy: BotArmyLlm.CircuitBreaker.policy(),
      requests: state.requests,
      errors: state.errors,
      provider_calls: state.provider_calls,
      provider_errors: state.provider_errors,
      provider_fallbacks: state.provider_fallbacks,
      latency_percentiles: compute_percentiles(state.latencies),
      provider_tokens_input: state.provider_tokens_input,
      provider_tokens_output: state.provider_tokens_output,
      provider_costs:
        state.provider_costs |> Enum.map(fn {k, v} -> {k, Decimal.to_string(v)} end) |> Map.new(),
      lane_requests: state.lane_requests,
      lane_latency_percentiles: compute_percentiles(state.lane_latencies),
      intent_requests: state.intent_requests,
      intent_latency_percentiles: compute_percentiles(state.intent_latencies),
      rag_indexed: state.rag_indexed,
      rag_searched: state.rag_searched
    }
  end

  defp compute_percentiles(latencies) do
    Enum.map(latencies, fn {provider, latency_list} ->
      sorted = Enum.sort(latency_list)
      count = length(sorted)

      {provider,
       %{
         p50: percentile(sorted, 0.50, count),
         p95: percentile(sorted, 0.95, count),
         p99: percentile(sorted, 0.99, count),
         min: Enum.min(sorted),
         max: Enum.max(sorted)
       }}
    end)
    |> Map.new()
  end

  defp percentile(sorted_list, percentile, count) when count > 0 do
    index = max(0, round(percentile * count) - 1)
    Enum.at(sorted_list, index, 0)
  end

  defp percentile(_, _, _), do: 0
end
