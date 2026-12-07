defmodule BotArmyLlm.Repo.Migrations.AddNodeToLlmQueuedJobs do
  use Ecto.Migration

  def change do
    alter table(:llm_queued_jobs) do
      add_if_not_exists(:node, :string)
    end

    create_if_not_exists(index(:llm_queued_jobs, [:node, :state]))
  end
end
