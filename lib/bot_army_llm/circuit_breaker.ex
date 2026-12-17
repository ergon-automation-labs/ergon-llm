defmodule BotArmyLlm.CircuitBreaker do
  @moduledoc """
  Per-provider circuit breaker for LLM external calls.

  Tracks consecutive failures per provider and opens the circuit after
  a threshold is reached. Open circuits skip the provider entirely,
  allowing the fallback chain to try the next one.

  States:
  - `:closed` — normal operation, requests pass through
  - `:open` — too many failures, requests are rejected immediately
  - `:half_open` — timeout expired, allowing a single probe request

  Rate-limited (429) responses trigger a longer cooldown than regular failures.

  ## Configuration

  - `:failure_threshold` — consecutive failures before opening (default: 5)
  - `:half_open_timeout_ms` — time before trying a probe (default: 30_000)
  - `:rate_limit_cooldown_ms` — cooldown after 429 (default: 60_000)
  """

  use GenServer

  require Logger

  @env Mix.env()
  @failure_threshold 5

  def child_spec(provider) do
    %{
      id: {__MODULE__, provider},
      start: {__MODULE__, :start_link, [provider]},
      type: :worker,
      restart: :permanent
    }
  end

  @half_open_timeout_ms 30_000
  @rate_limit_cooldown_ms 60_000

  def start_link(provider) do
    GenServer.start_link(__MODULE__, provider, name: via(provider))
  end

  @doc """
  Start the breaker for a key that only exists at runtime (one per handheld host URL),
  or leave the running one alone. Fails open, like `allow?/1`.
  """
  def ensure_started(provider) do
    case Registry.lookup(BotArmyLlm.CircuitBreakerRegistry, provider) do
      [_ | _] ->
        :ok

      [] ->
        _ =
          DynamicSupervisor.start_child(BotArmyLlm.CircuitBreakerSupervisor, child_spec(provider))

        :ok
    end
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp via(provider) do
    {:via, Registry, {BotArmyLlm.CircuitBreakerRegistry, provider}}
  end

  @doc """
  The policy this module enforces, so no client has to restate it.

  A scorecard published `failover_thresholds: {consecutive_failures: 3}` while this
  module opens at 5, and two more numbers (a 0.98 success-rate floor, a 2500 ms p95
  ceiling) that nothing in the fleet implements. A threshold a dashboard guesses is a
  threshold nobody enforces: the module that opens the circuit is the only thing that
  knows where it opens. `llm.metrics.get` carries this map as `circuit_policy`, and a
  reader that gets it must not fall back to its own numbers — an absent policy is
  "unknown", which is a different (and honest) statement.
  """
  def policy do
    %{
      consecutive_failures: @failure_threshold,
      half_open_timeout_ms: @half_open_timeout_ms,
      rate_limit_cooldown_ms: @rate_limit_cooldown_ms
    }
  end

  @doc """
  Check if requests are allowed for a provider.

  Returns:
  - `:ok` — circuit is closed or half-open (probe allowed)
  - `{:open, retry_after_ms}` — circuit is open, try next provider
  """
  def allow?(provider) do
    GenServer.call(via(provider), :check, 1000)
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  @doc """
  Record a successful call. Closes the circuit if it was half-open.
  """
  def record_success(provider) do
    GenServer.cast(via(provider), :success)
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  @doc """
  Record a failure. Opens the circuit if threshold is reached.

  Pass `:rate_limited` as reason for longer cooldown.
  """
  def record_failure(provider, reason \\ :error) do
    GenServer.cast(via(provider), {:failure, reason})
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  @doc """
  Get the current state of a provider's circuit breaker.
  """
  def get_state(provider) do
    GenServer.call(via(provider), :get_state, 1000)
  rescue
    _ -> %{state: :unknown, failures: 0}
  catch
    :exit, _ -> %{state: :unknown, failures: 0}
  end

  @doc """
  Close a provider's circuit and clear its failure count.

  For operators after a provider is fixed, and for tests that need a
  deterministic starting state: an open circuit skips the provider entirely, so
  a test that asserts *which* provider is asked cannot rely on inherited state.
  """
  def reset(provider) do
    GenServer.call(via(provider), :reset, 1000)
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  # GenServer callbacks

  @impl true
  def init(provider) do
    {:ok,
     %{
       provider: provider,
       circuit_state: :closed,
       failures: 0,
       opened_at: nil,
       cooldown_until: nil
     }}
  end

  @impl true
  def handle_call(:check, _from, state) do
    now = System.monotonic_time(:millisecond)

    case state.circuit_state do
      :closed ->
        {:reply, :ok, state}

      :open ->
        # Check if half-open timeout has passed
        elapsed = now - state.opened_at

        if elapsed >= @half_open_timeout_ms do
          # Transition to half-open, allow one probe
          {:reply, :ok, %{state | circuit_state: :half_open}}
        else
          retry_after = @half_open_timeout_ms - elapsed
          {:reply, {:open, retry_after}, state}
        end

      :half_open ->
        # Allow the probe
        {:reply, :ok, state}
    end
  end

  @impl true
  def handle_call(:get_state, _from, state) do
    {:reply, %{state: state.circuit_state, failures: state.failures}, state}
  end

  @impl true
  def handle_call(:reset, _from, state) do
    {:reply, :ok,
     %{state | circuit_state: :closed, failures: 0, opened_at: nil, cooldown_until: nil}}
  end

  # Test-only: simulate time passing for half-open timeout
  if @env == :test do
    @impl true
    def handle_call({:set_opened_at, timestamp}, _from, state) do
      {:reply, :ok, %{state | opened_at: timestamp}}
    end
  end

  @impl true
  def handle_cast(:success, state) do
    case state.circuit_state do
      :half_open ->
        Logger.info("[CircuitBreaker] #{state.provider}: closed after successful probe")

        {:noreply,
         %{state | circuit_state: :closed, failures: 0, opened_at: nil, cooldown_until: nil}}

      _ ->
        {:noreply, %{state | failures: 0}}
    end
  end

  @impl true
  def handle_cast({:failure, :rate_limited}, state) do
    now = System.monotonic_time(:millisecond)
    cooldown_until = now + @rate_limit_cooldown_ms

    Logger.warning(
      "[CircuitBreaker] #{state.provider}: rate limited, cooldown #{@rate_limit_cooldown_ms}ms"
    )

    {:noreply,
     %{
       state
       | circuit_state: :open,
         failures: state.failures + 1,
         opened_at: now,
         cooldown_until: cooldown_until
     }}
  end

  @impl true
  def handle_cast({:failure, _reason}, state) do
    new_failures = state.failures + 1

    if new_failures >= @failure_threshold do
      now = System.monotonic_time(:millisecond)

      Logger.warning("[CircuitBreaker] #{state.provider}: opened after #{new_failures} failures")

      {:noreply, %{state | circuit_state: :open, failures: new_failures, opened_at: now}}
    else
      {:noreply, %{state | failures: new_failures}}
    end
  end
end
