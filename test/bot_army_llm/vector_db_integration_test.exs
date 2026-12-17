defmodule BotArmyLlm.VectorDbIntegrationTest do
  @moduledoc """
  The one thing a mock repo can never prove: that a `vector` round-trips.

  Tagged `:integration` (excluded by default) because it needs a live PostgreSQL
  with the `vector` extension. Everything else about retrieval is tested against a
  stub; this test exists because on 2026-12-17 two different guesses about the
  pgvector type module each looked fine under a stub:

    * without `types:` Postgrex refused every statement — "type `vector` can not be
      handled by the types module Postgrex.DefaultTypes", so RAG had never served a
      row in production;
    * with `types: Pgvector.PostgresTypes` — a module that package does not ship —
      the bot could not open a single connection, and only the migration gate kept
      the previous release running.

  Run it with: mix test --only integration test/bot_army_llm/vector_db_integration_test.exs
  """

  use ExUnit.Case, async: false
  @moduletag :integration

  @document_id "pgvector-roundtrip-probe"

  setup do
    opts = [
      hostname: System.get_env("PGHOST", "127.0.0.1"),
      port: String.to_integer(System.get_env("PGPORT", "30006")),
      username: System.get_env("PGUSER", "postgres"),
      password: System.get_env("PGPASSWORD", "postgres"),
      database: System.get_env("PGDATABASE", "ergon_llm"),
      types: BotArmyLlm.PostgrexTypes,
      sync_connect: true
    ]

    case Postgrex.start_link(opts) do
      {:ok, conn} ->
        # The table is created by migration 20260315000004; a missing one is a real
        # failure, not a reason to skip, because then this test proves nothing.
        Postgrex.query!(conn, "DELETE FROM embeddings WHERE document_id = $1", [@document_id])

        # Clean up on a connection of our own: `conn` is linked to the process that
        # opened it and is already gone by the time `on_exit` runs.
        on_exit(fn ->
          {:ok, own} = Postgrex.start_link(opts)
          Postgrex.query!(own, "DELETE FROM embeddings WHERE document_id = $1", [@document_id])
        end)

        {:ok, conn: conn}

      {:error, reason} ->
        flunk(
          "no PostgreSQL with the vector extension at #{opts[:hostname]}:#{opts[:port]} — #{inspect(reason)}"
        )
    end
  end

  test "the repo's type module decodes a vector it just encoded", %{conn: conn} do
    vector = List.duplicate(0.125, 768)

    Postgrex.query!(
      conn,
      """
      INSERT INTO embeddings
        (document_id, document_type, source, content, embedding, inserted_at, updated_at, tenant_id)
      VALUES ($1, 'probe', 'integration', 'a vector that must come back the same length', $2, now(), now(), '00000000-0000-0000-0000-0000000000ff')
      """,
      [@document_id, vector]
    )

    %{rows: [[length, first]]} =
      Postgrex.query!(
        conn,
        """
        SELECT vector_dims(embedding),
               (string_to_array(trim(both '[]' from embedding::text), ','))[1]::float8
        FROM embeddings WHERE document_id = $1
        """,
        [@document_id]
      )

    # One row came back, which is the point: before `types:` was set the query could
    # not even be planned, and a module that does not exist could not open the socket.
    assert length == 768
    assert_in_delta first, 0.125, 0.0001

    # And the operator the search actually uses — `<=>` runs against this column or
    # `VectorStore.search/2` cannot answer at all.
    %{rows: [[similarity]]} =
      Postgrex.query!(
        conn,
        "SELECT 1 - (embedding <=> $1) FROM embeddings WHERE document_id = $2",
        [vector, @document_id]
      )

    assert_in_delta similarity, 1.0, 0.0001
  end
end

defmodule BotArmyLlm.RepoVectorIntegrationTest do
  @moduledoc """
  The same round trip as above, but through `BotArmyLlm.Repo` — the path a live
  `llm.rag.index` actually takes, including `CircuitBreakerRepo.insert/2`, the
  changeset, and `Pgvector.Ecto.Vector` encoding.

  It exists because raw Postgrex can be green while the bot still answers
  `:database_connection_failed`: on air 2026-12-17 the raw probe inserted a vector
  without complaint while every `VectorStore.index/1` call from the release failed,
  and the error tuple carries no Postgres message to diagnose with.
  """

  use ExUnit.Case, async: false
  import Ecto.Query, only: [from: 2]

  @moduletag :integration

  @document_id "repo-pgvector-roundtrip-probe"

  setup_all do
    config = [
      hostname: System.get_env("PGHOST", "127.0.0.1"),
      port: String.to_integer(System.get_env("PGPORT", "30006")),
      username: System.get_env("PGUSER", "postgres"),
      password: System.get_env("PGPASSWORD", "postgres"),
      database: System.get_env("PGDATABASE", "ergon_llm"),
      types: BotArmyLlm.PostgrexTypes,
      priv: "priv/repo",
      pool_size: 1,
      log: false
    ]

    Application.put_env(:bot_army_llm, BotArmyLlm.Repo, config)

    case BotArmyLlm.Repo.start_link() do
      {:ok, pid} -> {:ok, repo: pid}
      {:error, {:already_started, pid}} -> {:ok, repo: pid}
      {:error, reason} -> flunk("Repo could not start: #{inspect(reason)}")
    end
  end

  setup do
    BotArmyLlm.Repo.delete_all(
      from(e in BotArmyLlm.Schemas.Embedding, where: e.document_id == ^@document_id)
    )

    on_exit(fn ->
      BotArmyLlm.Repo.delete_all(
        from(e in BotArmyLlm.Schemas.Embedding, where: e.document_id == ^@document_id)
      )
    end)
  end

  test "VectorStore.index/1 stores a document the repo can read back" do
    doc = %{
      "document_id" => @document_id,
      "document_type" => "probe",
      "source" => "integration",
      "content" => "a repo round trip",
      "embedding" => List.duplicate(0.125, 768)
    }

    case BotArmyLlm.VectorStore.index(doc) do
      {:ok, _id} ->
        :ok

      other ->
        # `insert!/2` is not overridden by CircuitBreakerRepo, so it raises the real
        # exception instead of a tuple with the message thrown away.
        detail =
          try do
            BotArmyLlm.Repo.insert!(BotArmyLlm.Schemas.Embedding.changeset(doc))
            "insert! unexpectedly succeeded"
          rescue
            e -> Exception.format(:error, e, __STACKTRACE__)
          end

        flunk("""
        VectorStore.index/1 did not store the document: #{inspect(other)}

        Raw insert!: #{detail}

        If this is :database_connection_failed the Postgres message was swallowed by
        CircuitBreakerRepo.normalize/1 — query the database directly for the real error.
        """)
    end

    {:ok, results} = BotArmyLlm.VectorStore.search(List.duplicate(0.125, 768), limit: 3)

    assert [%{document_id: @document_id} | _] = results
  end
end
