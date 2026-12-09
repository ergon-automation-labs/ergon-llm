defmodule BotArmyLlm.NodeReservationRoutingTest do
  @moduledoc """
  A reservation that routing ignores is a note, not a lease.
  """

  use ExUnit.Case, async: false
  @moduletag :nats

  alias BotArmyLlm.NATS.Consumer
  alias BotArmyLlm.NodeReservation

  defmodule Fleet do
    @moduledoc false
    def node_status do
      [
        %{name: :mini, healthy: true, url: "http://mini.test:11434", urls: []},
        %{name: :air, healthy: true, url: "http://air.test:11434", urls: []}
      ]
    end
  end

  defmodule RotatorStub do
    @moduledoc false
    def next(eligible) do
      send(self(), {:rotated, eligible})
      eligible |> List.first() |> to_string()
    end
  end

  setup do
    previous = [
      {:ollama_health_checker, Application.get_env(:bot_army_llm, :ollama_health_checker)},
      {:node_rotator, Application.get_env(:bot_army_llm, :node_rotator)},
      {:node_reservation_http, Application.get_env(:bot_army_llm, :node_reservation_http)}
    ]

    Application.put_env(:bot_army_llm, :ollama_health_checker, Fleet)
    Application.put_env(:bot_army_llm, :node_rotator, RotatorStub)

    Application.put_env(:bot_army_llm, :node_reservation_http, fn _url ->
      {:error, :unreachable}
    end)

    NodeReservation.reset()

    on_exit(fn ->
      NodeReservation.reset()

      Enum.each(previous, fn
        {key, nil} -> Application.delete_env(:bot_army_llm, key)
        {key, value} -> Application.put_env(:bot_army_llm, key, value)
      end)
    end)

    :ok
  end

  test "the rotator is never offered a reserved node" do
    assert Consumer.rotation_node("round-robin") in ["mini", "air"]

    # Vacuity guard: the list is fed by the health view, so prove it has both
    # nodes before asserting that one goes missing.
    assert_received {:rotated, [_, _] = both}
    assert Enum.sort(both) == [:air, :mini]

    assert {:ok, _lease} = NodeReservation.reserve("mini", model: "qwen4:35b-a3b-q4_K_M")

    assert Consumer.rotation_node("round-robin") == "air"
    assert_received {:rotated, [:air]}
  end

  test "with every node held the sentinel stays a sentinel, so routing refuses visibly" do
    assert {:ok, _} = NodeReservation.reserve("mini", model: "big")
    assert {:ok, _} = NodeReservation.reserve("air", model: "big")

    assert Consumer.rotation_node("round-robin") == "round-robin"
  end
end
