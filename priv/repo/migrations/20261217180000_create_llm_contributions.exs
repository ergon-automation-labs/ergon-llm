defmodule BotArmyLlm.Repo.Migrations.CreateLlmContributions do
  use Ecto.Migration

  @moduledoc false

  # No backfill: before llm 0.20.6 nothing recorded which host answered a request, so
  # any earlier row would be a guess about the split.
  def change do
    create table(:llm_contributions, primary_key: false) do
      add(:day, :date, null: false)
      add(:host, :string, null: false)
      add(:kind, :string, null: false)
      add(:requests, :bigint, null: false, default: 0)
      add(:items, :bigint, null: false, default: 0)
      add(:tokens, :bigint, null: false, default: 0)
      add(:busy_ms, :bigint, null: false, default: 0)
      add(:updated_at, :utc_datetime, null: false)
    end

    create(unique_index(:llm_contributions, [:day, :host, :kind]))

    create(
      constraint(:llm_contributions, :llm_contributions_kind_valid,
        check: "kind IN ('embed', 'rerank')"
      )
    )
  end
end
