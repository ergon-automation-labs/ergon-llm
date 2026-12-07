defmodule BotArmyLlm.JobRestorer do
  @moduledoc """
  Puts the jobs recorded as pending back in the triage queue when the bot starts.

  The database may not be reachable the moment the bot boots, so a failed read is tried again every
  `retry_ms` for `attempts` tries. A read that succeeds and finds nothing is the normal case and
  ends it. If every try fails, it says so in the log and stops; the jobs stay recorded, and the
  next start tries again.
  """
  use GenServer, restart: :temporary
  require Logger

  alias BotArmyLlm.NATS.Consumer

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts)

  @impl true
  def init(opts) do
    state = %{
      attempts: Keyword.get(opts, :attempts, 24),
      retry_ms: Keyword.get(opts, :retry_ms, 5_000),
      restore: Keyword.get(opts, :restore, &Consumer.restore_jobs/0)
    }

    {:ok, state, {:continue, :restore}}
  end

  @impl true
  def handle_continue(:restore, state), do: attempt(state)

  @impl true
  def handle_info(:retry, state), do: attempt(state)

  defp attempt(%{attempts: left} = state) do
    case state.restore.() do
      {:ok, %{restored: 0, failed: 0}} ->
        {:stop, :normal, state}

      {:ok, %{restored: restored, failed: failed}} ->
        Logger.info("[JobRestorer] put #{restored} job(s) back in the queue, closed #{failed}")
        {:stop, :normal, state}

      :error when left > 1 ->
        Process.send_after(self(), :retry, state.retry_ms)
        {:noreply, %{state | attempts: left - 1}}

      :error ->
        Logger.error("[JobRestorer] the job record could not be read; pending jobs stay recorded")
        {:stop, :normal, state}
    end
  end
end
