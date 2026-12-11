defmodule BotArmyLlm.Repo.Migrations.AddOutcomeToTokenUsage do
  use Ecto.Migration

  @moduledoc false

  def change do
    alter table(:token_usage) do
      add(:outcome, :string)
      add(:error_type, :string)
    end

    create(index(:token_usage, [:outcome]))

    # No backfill on purpose. Every row written before this migration came from a
    # success path, so `outcome = 'success'` would be *probably* right -- and the
    # weekly report would then average a guess into a success rate. NULL means
    # "recorded before outcomes existed", which the door reports separately.
    create(
      constraint(:token_usage, :token_usage_outcome_valid,
        check: "outcome IS NULL OR outcome IN ('success', 'error')"
      )
    )
  end
end
