defmodule BotArmyLlm.RerankRagTest.Recorder do
  @moduledoc """
  Holds the three things a reranked search is judged on: what the vector store was
  asked for, what the reranker was shown, and what was published.
  """

  use Agent

  def start do
    # Idempotent on purpose: a previous test's agent can outlive its test process
    # (the stubs hold it by name), and `{:error, {:already_started, _}}` failing a
    # setup is a test-harness complaint, not a symptom. Reset the state instead.
    case Agent.start_link(fn -> initial() end, name: __MODULE__) do
      {:ok, pid} ->
        {:ok, pid}

      {:error, {:already_started, pid}} ->
        Agent.update(__MODULE__, fn _ -> initial() end)
        {:ok, pid}
    end
  end

  defp initial do
    %{pid: nil, search_opts: nil, rerank_calls: [], rerank_response: {:ok, []}, rows: []}
  end

  def put(key, value), do: Agent.update(__MODULE__, &Map.put(&1, key, value))
  def get(key), do: Agent.get(__MODULE__, &Map.get(&1, key))

  def record_rerank(query, documents) do
    Agent.update(__MODULE__, fn state ->
      %{state | rerank_calls: state.rerank_calls ++ [{query, documents}]}
    end)
  end
end

defmodule BotArmyLlm.RerankRagTest.LlmClient do
  @moduledoc "Embed answers instantly; rerank answers with whatever the test queued."

  alias BotArmyLlm.RerankRagTest.Recorder

  def embed(text, _model \\ nil) when is_binary(text) do
    {:ok, %{embedding: [0.1, 0.2, 0.3], model_used: "stub", latency_ms: 1}}
  end

  def rerank(query, documents) do
    Recorder.record_rerank(query, documents)
    Recorder.get(:rerank_response)
  end
end

defmodule BotArmyLlm.RerankRagTest.VectorStore do
  @moduledoc "Returns a fixed candidate set and remembers the limit it was given."

  alias BotArmyLlm.RerankRagTest.Recorder

  def index(_doc), do: {:ok, "id"}

  def search(_vector, opts \\ []) do
    Recorder.put(:search_opts, opts)
    {:ok, Recorder.get(:rows)}
  end

  def delete_by_document_id(_), do: :ok
  def list_by_type(_), do: {:ok, []}
end

defmodule BotArmyLlm.RerankRagTest.Publisher do
  @moduledoc "Sends every published event to the test process instead of NATS."

  alias BotArmyLlm.RerankRagTest.Recorder

  def publish(event) do
    send(Recorder.get(:pid), {:published, event})
    :ok
  end
end

defmodule BotArmyLlm.Handlers.RerankRagTest do
  @moduledoc """
  What a reranked `llm.rag.search` actually returns.

  The reranker is worthless if the handler still asks the vector store for five rows:
  a cross-encoder can only reorder what it is shown. So the assertions here are on the
  three visible facts — the limit handed to the vector store, the text handed to the
  reranker, and the payload published back — rather than on the private function that
  joins them.
  """
  use ExUnit.Case, async: false
  @moduletag :handlers

  alias BotArmyLlm.Handlers.RAGHandler
  alias BotArmyLlm.RerankRagTest.{LlmClient, Publisher, Recorder, VectorStore}

  @env_keys [
    "BOT_ARMY_LLM_RERANK_URL",
    "BOT_ARMY_LLM_RERANK_CANDIDATE_FACTOR"
  ]

  defp rows(count) do
    Enum.map(0..(count - 1), fn i ->
      %{
        document_id: "doc-#{i}",
        document_type: "note",
        source: "test",
        content: "candidate #{i}",
        similarity: 1.0 - i / 100
      }
    end)
  end

  setup do
    previous = Map.new(@env_keys, &{&1, System.get_env(&1)})

    on_exit(fn ->
      Enum.each(previous, fn
        {key, nil} -> System.delete_env(key)
        {key, value} -> System.put_env(key, value)
      end)
    end)

    Application.put_env(:bot_army_llm, :llm_client, LlmClient)
    Application.put_env(:bot_army_llm, :vector_store, VectorStore)
    Application.put_env(:bot_army_llm, :publisher, Publisher)

    on_exit(fn ->
      Application.put_env(:bot_army_llm, :llm_client, BotArmyLlm.LlmClient)
      Application.put_env(:bot_army_llm, :vector_store, BotArmyLlm.VectorStore)
      Application.delete_env(:bot_army_llm, :publisher)
    end)

    {:ok, _} = Recorder.start()
    Recorder.put(:pid, self())
    Recorder.put(:rows, rows(12))
    :ok
  end

  defp search_message(payload_overrides \\ %{}) do
    %{
      "event_id" => UUID.uuid4(),
      "event" => "llm.rag.search",
      "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "source" => "test",
      "source_node" => "test",
      "triggered_by" => "manual",
      "schema_version" => "1.0",
      "payload" =>
        Map.merge(%{"query" => "where does the embedder live", "limit" => 5}, payload_overrides)
    }
  end

  defp published_payload do
    assert_receive {:published, event}
    event["payload"]
  end

  # Rows come back from the vector store with atom keys and leave on the wire as
  # JSON objects. The publisher stub hands over the event before encoding, so these
  # two read either shape and the assertions can be about values, not key types.
  defp field(row, key) when is_map(row) do
    Map.get(row, key) || Map.get(row, to_string(key))
  end

  defp doc_ids(payload), do: Enum.map(payload["results"], &field(&1, :document_id))

  test "with a reranker configured, search over-fetches and returns the reranked order" do
    System.put_env("BOT_ARMY_LLM_RERANK_URL", "http://127.0.0.1:8093")

    # Best-first, and deliberately the reverse of the vector order: if the handler
    # ignored the ranking, this test would still pass on count and fail on order.
    Recorder.put(:rerank_response, {:ok, 0..11 |> Enum.map(&%{index: 11 - &1, score: 9.0 - &1})})

    assert :ok = RAGHandler.handle_search(search_message())

    assert Recorder.get(:search_opts)[:limit] == 20

    payload = published_payload()
    assert payload["reranked"] == true
    assert payload["candidates"] == 12
    assert payload["count"] == 5

    assert doc_ids(payload) == ["doc-11", "doc-10", "doc-9", "doc-8", "doc-7"]

    assert Enum.map(payload["results"], &field(&1, :rerank_score)) == [9.0, 8.0, 7.0, 6.0, 5.0]
    # The vector store's own fields survive the reordering.
    assert Enum.all?(payload["results"], &is_number(field(&1, :similarity)))
  end

  test "a caller can ask for the vector order and gets no rerank call at all" do
    System.put_env("BOT_ARMY_LLM_RERANK_URL", "http://127.0.0.1:8093")

    assert :ok = RAGHandler.handle_search(search_message(%{"rerank" => false}))

    assert Recorder.get(:search_opts)[:limit] == 5
    assert Recorder.get(:rerank_calls) == []

    payload = published_payload()
    assert payload["reranked"] == false
    assert doc_ids(payload) == ~w(doc-0 doc-1 doc-2 doc-3 doc-4)
  end

  test "no reranker configured behaves exactly like opt-out — and never calls one" do
    assert :ok = RAGHandler.handle_search(search_message())

    assert Recorder.get(:search_opts)[:limit] == 5
    assert Recorder.get(:rerank_calls) == []
    assert published_payload()["reranked"] == false
  end

  test "a reranker that is down degrades to vector order instead of failing the search" do
    System.put_env("BOT_ARMY_LLM_RERANK_URL", "http://127.0.0.1:8093")
    Recorder.put(:rerank_response, {:error, {:connection_error, :timeout}})

    assert :ok = RAGHandler.handle_search(search_message())

    payload = published_payload()
    assert payload["reranked"] == false
    assert payload["candidates"] == 12
    assert doc_ids(payload) == ~w(doc-0 doc-1 doc-2 doc-3 doc-4)
    refute Enum.any?(payload["results"], &Map.has_key?(&1, "rerank_score"))
  end

  test "candidates are truncated before they reach the model" do
    System.put_env("BOT_ARMY_LLM_RERANK_URL", "http://127.0.0.1:8093")

    long = String.duplicate("x", 5_000)
    Recorder.put(:rows, [%{document_id: "long", content: long, similarity: 0.9} | rows(11)])

    assert :ok = RAGHandler.handle_search(search_message())
    assert_receive {:published, _}

    [{_query, documents}] = Recorder.get(:rerank_calls)
    assert length(documents) == 12
    assert hd(documents) == String.duplicate("x", 2_000)
  end

  test "a limit larger than the candidate set is not padded or repeated" do
    System.put_env("BOT_ARMY_LLM_RERANK_URL", "http://127.0.0.1:8093")
    Recorder.put(:rows, rows(3))
    Recorder.put(:rerank_response, {:ok, [%{index: 2, score: 1.0}, %{index: 0, score: 0.5}]})

    assert :ok = RAGHandler.handle_search(search_message(%{"limit" => 5}))

    payload = published_payload()
    assert payload["candidates"] == 3
    assert payload["count"] == 2
    assert doc_ids(payload) == ~w(doc-2 doc-0)
  end
end
