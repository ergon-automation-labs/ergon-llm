defmodule BotArmyLlm.Schemas.QueuedJob do
  use Ecto.Schema

  @primary_key {:job_id, :string, autogenerate: false}

  schema "llm_queued_jobs" do
    field(:subject, :string)
    field(:lane, :string)
    field(:caller, :string)
    field(:caller_bot, :string)
    field(:node, :string)
    field(:payload, :map)
    field(:state, :string, default: "pending")
    field(:attempts, :integer, default: 0)
    field(:enqueued_at, :utc_datetime)
    field(:heartbeat_at, :utc_datetime)
    field(:finished_at, :utc_datetime)

    timestamps(type: :utc_datetime)
  end
end
