defmodule BotArmyLlm.Repo.Migrations.AllowDeclinedOutcomeOnTokenUsage do
  use Ecto.Migration

  @moduledoc false

  # `declined` is a chat request this node left unanswered because no provider here could serve
  # it, so a peer that can is the one that answers. It is neither a success nor a failure of this
  # node, and a row for it is what keeps a request nobody served from vanishing from the ledger.
  def up do
    drop(constraint(:token_usage, :token_usage_outcome_valid))

    create(
      constraint(:token_usage, :token_usage_outcome_valid,
        check: "outcome IS NULL OR outcome IN ('success', 'error', 'declined')"
      )
    )
  end

  def down do
    drop(constraint(:token_usage, :token_usage_outcome_valid))

    create(
      constraint(:token_usage, :token_usage_outcome_valid,
        check: "outcome IS NULL OR outcome IN ('success', 'error')"
      )
    )
  end
end
