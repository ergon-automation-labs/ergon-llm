defmodule BotArmyLlm.DurableJobs do
  @moduledoc """
  The record of async jobs that have been accepted and not yet finished, so a restart does not
  lose them.

  A row is written before the caller is told `accepted`, and closed when the job completes, fails
  or is cancelled. On boot every `pending` row is put back in the queue.

  What is stored is the request as it arrived on the wire. A sealed request is therefore stored as
  its ciphertext and opened again when it is restored; its plain text is never written down.

  Every call here is safe to make with the database down or the repo not running: it logs and
  answers `:error`, and the job runs from memory as it always did. A job that cannot be recorded is
  not refused for it.

  The storage itself is `BotArmyLlm.DurableJobs.EctoStore` unless `:durable_jobs_store` names
  another module with the same four functions.
  """

  require Logger

  @callback available?() :: boolean()
  @callback insert(map()) :: :ok
  @callback close(String.t(), String.t()) :: :ok
  @callback pending(String.t()) :: [map()]
  @callback started(String.t()) :: :ok

  @doc """
  The name this node records jobs under and restores them by: `NODE_NAME` from the pillar. A job
  belongs to the node that accepted it, because air and mini may share one database and a node
  that restored the other's pending rows would run those jobs a second time. `nil` when the node
  has no name, in which case jobs are recorded without an owner and nothing is restored.
  """
  @spec node_name() :: String.t() | nil
  def node_name do
    name =
      Application.get_env(:bot_army_llm, :durable_jobs_node) ||
        BotArmyLibraryRuntime.ConfigLoader.get("NODE_NAME", nil)

    case name do
      value when is_binary(value) and value not in ["", "unknown"] -> value
      _ -> nil
    end
  end

  defp store, do: Application.get_env(:bot_army_llm, :durable_jobs_store, __MODULE__.EctoStore)

  @doc "Whether the store can be written to."
  def available?, do: store().available?()

  @doc "Records an accepted job as pending."
  @spec record(String.t(), String.t(), String.t(), map()) :: :ok | :error
  def record(job_id, subject, lane, wire_payload) when is_binary(job_id) do
    guarded("record #{job_id}", fn ->
      store().insert(%{
        job_id: job_id,
        subject: subject,
        lane: lane,
        caller: wire_payload["_caller"],
        caller_bot: wire_payload["_caller_bot"],
        node: node_name(),
        payload: wire_payload,
        state: "pending",
        enqueued_at: now()
      })
    end)
  end

  @doc "Closes a job: `completed`, `failed` or `cancelled`."
  @spec finish(String.t(), String.t()) :: :ok | :error
  def finish(job_id, state) when state in ["completed", "failed", "cancelled"] do
    guarded("finish #{job_id}", fn -> store().close(job_id, state) end)
  end

  @doc """
  This node's jobs that are still pending, oldest first. Another node's rows are never returned.
  A node with no name restores nothing and says so. `:error` when the database cannot be read.
  """
  @spec pending() :: {:ok, [map()]} | :error
  def pending do
    case node_name() do
      nil ->
        Logger.error(
          "[DurableJobs] NODE_NAME is not set: not restoring any job, none are this node's"
        )

        {:ok, []}

      node ->
        case guarded("pending", fn -> {:ok, store().pending(node)} end) do
          {:ok, jobs} -> {:ok, jobs}
          _ -> :error
        end
    end
  end

  @doc """
  Counts a start: the job left the queue and began to run. A job that has started and never
  finished, again and again across restarts, is the one that may be what is stopping the bot.
  """
  @spec mark_started(String.t()) :: :ok | :error
  def mark_started(job_id) do
    guarded("mark_started #{job_id}", fn -> store().started(job_id) end)
  end

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)

  defp guarded(what, fun) do
    if available?() do
      try do
        fun.()
      rescue
        error ->
          Logger.warning("[DurableJobs] #{what} failed: #{Exception.message(error)}")
          :error
      catch
        :exit, reason ->
          Logger.warning("[DurableJobs] #{what} failed: #{inspect(reason)}")
          :error
      end
    else
      :error
    end
  end
end
