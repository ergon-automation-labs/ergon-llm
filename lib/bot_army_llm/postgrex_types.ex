# Defines BotArmyLlm.PostgrexTypes via Postgrex.Types.define (pgvector + Ecto).
# Do not wrap in defmodule PostgrexTypes — define() creates that module.
#
# Why this file has to exist: `pgvector` 0.3.1 ships `Pgvector.Extensions.Vector`,
# not a ready-made type module, so a repo configured with `types:` pointing at a
# module nobody defined cannot decode the `vector` column the embeddings table is
# built on. Measured on air 2026-12-17 twice over — first RAG failed with "type
# `vector` can not be handled by the types module Postgrex.DefaultTypes", then a
# guess at `Pgvector.PostgresTypes` (which does not exist in that package) stopped
# the release from opening a single database connection, and the migration gate
# refused to restart the bot, which is the only reason the old one kept serving.
#
# bot_army_terrain does the same thing for the graph tables.
defmodule BotArmyLlm.PostgrexTypesSetup do
  @moduledoc false
  alias Ecto.Adapters.Postgres

  Postgrex.Types.define(
    BotArmyLlm.PostgrexTypes,
    Pgvector.extensions() ++ Postgres.extensions(),
    []
  )
end
