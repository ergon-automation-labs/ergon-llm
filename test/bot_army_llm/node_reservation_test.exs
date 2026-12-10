defmodule BotArmyLlm.NodeReservationTest do
  @moduledoc """
  A lease is only as good as its refusal, so these tests refuse.

  Every node here answers from a fake, not from a GPU: a test that needs a real
  21 GiB model to observe a ceiling is a test that will not run in CI.
  """

  use ExUnit.Case, async: false

  alias BotArmyLlm.NodeReservation

  @gib 1_073_741_824
  @mini "http://127.0.0.1:11434"
  @air "http://127.0.0.1:11435"
  @qwen4 "qwen4:35b-a3b-q4_K_M"

  setup do
    previous_http = Application.get_env(:bot_army_llm, :node_reservation_http)
    previous_lookup = Application.get_env(:bot_army_llm, :node_reservation_node_lookup)

    {:ok, answers} = Agent.start_link(fn -> %{} end)
    {:ok, ps} = Agent.start_link(fn -> %{} end)

    # Tags are static; /api/ps is the part the witness watches, so the test moves it.
    respond = fn url, body ->
      if String.ends_with?(url, "/api/ps") do
        Agent.update(ps, &Map.put(&1, url, {:ok, body}))
      else
        Agent.update(answers, &Map.put(&1, url, {:ok, body}))
      end
    end

    http = fn url ->
      cond do
        String.ends_with?(url, "/api/ps") ->
          Agent.get(ps, &Map.get(&1, url, {:ok, %{"models" => []}}))

        true ->
          Agent.get(answers, &Map.get(&1, url, {:error, :unreachable}))
      end
    end

    respond.(@mini <> "/api/tags", %{
      "models" => [
        %{"name" => @qwen4, "size" => round(37.0 * @gib)},
        %{"name" => "qwen3.5:2b", "size" => round(3.3 * @gib)},
        %{"name" => "clef-flash:latest", "size" => round(12.7 * @gib)}
      ]
    })

    Application.put_env(:bot_army_llm, :node_reservation_http, http)
    Application.put_env(:bot_army_llm, :node_reservation_node_lookup, &lookup/1)

    assert Process.whereis(NodeReservation), "the reservation store is not running"
    NodeReservation.reset()

    on_exit(fn ->
      NodeReservation.reset()

      restore(:node_reservation_http, previous_http)
      restore(:node_reservation_node_lookup, previous_lookup)
    end)

    %{respond: respond}
  end

  defp lookup("mini"), do: {:ok, @mini}
  defp lookup("air"), do: {:ok, @air}
  defp lookup(_name), do: {:error, ["air", "mini"]}

  test "reserving a node holds it, names the holder, and reads the model's size" do
    assert {:ok, lease} = NodeReservation.reserve("mini", model: @qwen4, by: "agent:test")

    assert lease.node == "mini"
    assert lease.model == @qwen4
    assert lease.by == "agent:test"
    assert lease.size_gib == 37.0
    assert NodeReservation.reserved?("mini")
    assert NodeReservation.reserved_names() == ["mini"]
    assert %DateTime{} = DateTime.from_iso8601(lease.reserved_until) |> elem(1)
  end

  test "a node the health view does not know is refused by name, not by atom" do
    assert {:error, sentence} = NodeReservation.reserve("minni", model: @qwen4)
    assert sentence =~ "no node named \"minni\""
    assert sentence =~ "air, mini"
  end

  test "a reservation without a model is refused: the model is what the lease protects" do
    assert {:error, sentence} = NodeReservation.reserve("mini", [])
    assert sentence =~ "needs a model"
  end

  test "an absurd ttl is refused, not silently clamped" do
    assert {:error, sentence} =
             NodeReservation.reserve("mini", model: @qwen4, ttl_ms: 9 * 3_600_000)

    assert sentence =~ "ceiling is 480 minutes"

    assert {:error, sentence} = NodeReservation.reserve("mini", model: @qwen4, ttl_ms: 0)
    assert sentence =~ "positive integer"
  end

  test "a small model may load beside the lease; an oversized one is refused with the lease's words" do
    {:ok, _lease} = NodeReservation.reserve("mini", model: @qwen4, by: "agent:test")

    # The model the lease protects, a model that fits, and a machine nobody holds.
    assert :ok = NodeReservation.permit?("mini", @qwen4)
    assert :ok = NodeReservation.permit?("mini", "qwen3.5:2b")
    assert :ok = NodeReservation.permit?("air", "clef-flash:latest")
    assert :ok = NodeReservation.permit?(nil, "clef-flash:latest")

    assert {:error, sentence} = NodeReservation.permit?("mini", "clef-flash:latest")
    assert sentence =~ "mini is reserved for #{@qwen4}"
    assert sentence =~ "12.7 GiB"
    assert sentence =~ "at or below 10.0 GiB"
    assert sentence =~ "make llm-node-release NODE=mini"
    assert sentence =~ "agent:test"
  end

  test "an unreadable size is not a refusal" do
    {:ok, _lease} = NodeReservation.reserve("mini", model: @qwen4)
    # No tags were published for air, so nothing can be said about a model there.
    Application.put_env(:bot_army_llm, :node_reservation_http, fn _url ->
      {:error, :econnrefused}
    end)

    assert :ok = NodeReservation.permit?("mini", "clef-flash:latest")
  end

  test "release answers whether anything was held and stops the refusal" do
    {:ok, _lease} = NodeReservation.reserve("mini", model: @qwen4)
    assert {:error, _sentence} = NodeReservation.permit?("mini", "clef-flash:latest")

    assert {:ok, true} = NodeReservation.release("mini")
    assert {:ok, false} = NodeReservation.release("mini")
    refute NodeReservation.reserved?("mini")
    assert NodeReservation.reserved_names() == []
    assert :ok = NodeReservation.permit?("mini", "clef-flash:latest")
  end

  test "a lease ends at its deadline" do
    {:ok, _lease} = NodeReservation.reserve("mini", model: @qwen4, ttl_ms: 30)
    assert NodeReservation.reserved?("mini")
    Process.sleep(120)
    refute NodeReservation.reserved?("mini")
  end

  test "the witness records an eviction when a resident model vanishes", %{respond: respond} do
    respond.(@mini <> "/api/ps", %{
      "models" => [%{"name" => @qwen4, "size" => round(21.1 * @gib)}]
    })

    {:ok, _lease} = NodeReservation.reserve("mini", model: @qwen4, by: "agent:test")

    send(self(), :noop)
    witness()
    assert %{evictions: []} = NodeReservation.status()

    respond.(@mini <> "/api/ps", %{"models" => [%{"name" => "clef-flash:latest"}]})
    witness()

    assert %{evictions: [event]} = NodeReservation.status()
    assert event.model == @qwen4
    assert event.node == "mini"
    assert event.by == "agent:test"
    assert event.resident == ["clef-flash:latest"]

    # The same eviction is reported once, not once per tick.
    witness()
    assert %{evictions: [_single]} = NodeReservation.status()
  end

  test "a model that was never resident is not an eviction", %{respond: respond} do
    respond.(@mini <> "/api/ps", %{"models" => []})
    {:ok, _lease} = NodeReservation.reserve("mini", model: @qwen4)

    witness()
    witness()

    assert %{evictions: []} = NodeReservation.status()
  end

  test "a witness that cannot read the node says so once, and says when it can again" do
    {:ok, _lease} = NodeReservation.reserve("mini", model: @qwen4, by: "agent:test")

    Application.put_env(:bot_army_llm, :node_reservation_http, fn _url ->
      {:error, :econnrefused}
    end)

    log = ExUnit.CaptureLog.capture_log(fn -> witness() end)
    assert log =~ "the eviction witness is blind"
    assert %{reservations: [%{blind: true}]} = NodeReservation.status()

    # A second blind tick does not repeat the warning.
    assert ExUnit.CaptureLog.capture_log(fn -> witness() end) == ""

    Application.put_env(:bot_army_llm, :node_reservation_http, fn _url ->
      {:ok, %{"models" => [%{"name" => @qwen4}]}}
    end)

    log = ExUnit.CaptureLog.capture_log(fn -> witness() end)
    assert log =~ "can read "
    assert %{reservations: [%{blind: false}]} = NodeReservation.status()
    # Silence is not calm: a blind witness must not report an eviction either.
    assert %{evictions: []} = NodeReservation.status()
  end

  test "the client the witness uses has a pool of its own, not the proxy's optional one" do
    request = Finch.build(:get, "http://127.0.0.1:1/api/tags")

    result =
      try do
        Finch.request(request, BotArmyLlm.NodeReservation.Finch, receive_timeout: 1_000)
      rescue
        error -> {:raised, error}
      catch
        kind, reason -> {kind, reason}
      end

    assert match?({:error, _}, result),
           "the reservation's HTTP client would answer every request with :unreachable " <>
             "at runtime; it got: #{inspect(result)}"
  end

  defp witness do
    send(Process.whereis(NodeReservation), :witness)
    :sys.get_state(NodeReservation)
  end

  defp restore(key, nil), do: Application.delete_env(:bot_army_llm, key)
  defp restore(key, value), do: Application.put_env(:bot_army_llm, key, value)
end
