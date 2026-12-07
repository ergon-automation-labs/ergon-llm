defmodule BotArmyLlm.Repo.Migrations.CreateLlmQueuedJobs do
  use Ecto.Migration

  def change do
    create_if_not_exists table(:llm_queued_jobs, primary_key: false) do
      add(:job_id, :string, primary_key: true)
      add(:subject, :string, null: false)
      add(:lane, :string, null: false)
      add(:caller, :string)
      add(:caller_bot, :string)
      add(:payload, :map, null: false)
      add(:state, :string, null: false, default: "pending")
      add(:attempts, :integer, null: false, default: 0)
      add(:enqueued_at, :utc_datetime, null: false)
      add(:heartbeat_at, :utc_datetime)
      add(:finished_at, :utc_datetime)

      timestamps(type: :utc_datetime)
    end

    create_if_not_exists(index(:llm_queued_jobs, [:state]))
    create_if_not_exists(index(:llm_queued_jobs, [:caller_bot, :state]))
  end
end
