defmodule BotArmyLlm.Test.MemoryJobStore do
  @moduledoc false
  # Stands in for the job record in tests: an Agent, so a test can write, "restart" by reading, and
  # restore without a database.
  @behaviour BotArmyLlm.DurableJobs

  @name __MODULE__

  def start, do: Agent.start_link(fn -> %{} end, name: @name)

  def stop do
    if Process.whereis(@name), do: Agent.stop(@name)
  catch
    :exit, _ -> :ok
  end

  def rows, do: Agent.get(@name, & &1)

  @impl true
  def available?, do: Process.whereis(@name) != nil

  @impl true
  def insert(row) do
    Agent.update(@name, &Map.put_new(&1, row.job_id, Map.merge(%{attempts: 0}, row)))
  end

  @impl true
  def close(job_id, state) do
    Agent.update(@name, fn rows ->
      case rows do
        %{^job_id => %{state: "pending"} = row} -> Map.put(rows, job_id, %{row | state: state})
        _ -> rows
      end
    end)
  end

  @impl true
  def pending(node) do
    @name
    |> Agent.get(&Map.values/1)
    |> Enum.filter(&(&1.state == "pending" and Map.get(&1, :node) == node))
    |> Enum.sort_by(& &1.enqueued_at, DateTime)
  end

  @impl true
  def started(job_id) do
    Agent.update(@name, fn rows ->
      case rows do
        %{^job_id => row} -> Map.put(rows, job_id, %{row | attempts: row.attempts + 1})
        _ -> rows
      end
    end)
  end
end
