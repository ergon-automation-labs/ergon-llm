defmodule BotArmyLlm.DurableJobs.EctoStore do
  @moduledoc false
  @behaviour BotArmyLlm.DurableJobs

  import Ecto.Query
  alias BotArmyLlm.Schemas.QueuedJob

  defp repo, do: Application.get_env(:bot_army_llm, :repo, BotArmyLlm.Repo)

  @impl true
  def available?, do: Process.whereis(repo()) != nil

  @impl true
  def insert(row) do
    repo().insert!(struct!(QueuedJob, row), on_conflict: :nothing)
    :ok
  end

  @impl true
  def close(job_id, state) do
    now = now()

    job_id
    |> close_query()
    |> repo().update_all(set: [state: state, finished_at: now, updated_at: now])

    :ok
  end

  @impl true
  def pending, do: repo().all(pending_query())

  @impl true
  def started(job_id) do
    from(j in QueuedJob, where: j.job_id == ^job_id)
    |> repo().update_all(inc: [attempts: 1], set: [updated_at: now()])

    :ok
  end

  @doc false
  def close_query(job_id),
    do: from(j in QueuedJob, where: j.job_id == ^job_id and j.state == "pending")

  @doc false
  def pending_query,
    do: from(j in QueuedJob, where: j.state == "pending", order_by: [asc: j.enqueued_at])

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)
end
