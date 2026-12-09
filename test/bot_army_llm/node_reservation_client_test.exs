defmodule BotArmyLlm.NodeReservationClientTest do
  @moduledoc """
  The lease has to be on the request path, not beside it.

  A model pinned to a reserved node is refused when it is too big to sit beside
  the lease, and passes the gate when it is small enough — the second half
  matters as much as the first, or a reservation becomes a maintenance window.
  """

  use ExUnit.Case, async: false
  @moduletag :core

  alias BotArmyLlm.NodeReservation

  @gib 1_073_741_824
  @qwen4 "qwen4:35b-a3b-q4_K_M"

  defmodule Health do
    @moduledoc false
    # Declared here, not in the outer module: a module attribute is not visible
    # across the module boundary and reads as nil, which would make the lease's
    # url nil and every size unreadable — a test that passes for the wrong reason.
    @mini "http://mini.test:11434"

    def node_status do
      [%{name: :mini, healthy: true, url: @mini, urls: []}]
    end

    def best_ollama_node(_complexity), do: {:ok, {@mini, "m-mini"}}

    def best_ollama_node(_complexity, "mini"), do: {:ok, {@mini, "m-mini"}}
    def best_ollama_node(_complexity, _other), do: {:error, :no_healthy_nodes}

    def owner_of_url(@mini), do: :mini
    def owner_of_url(_url), do: nil

    def load_acceptable?, do: true
  end

  setup do
    models =
      Jason.encode!([
        %{"model" => "m-mini", "node" => "mini"},
        %{"model" => "m-small", "node" => "mini"}
      ])

    System.put_env("LOCAL_OLLAMA_MODELS", models)
    Application.put_env(:bot_army_llm, :ollama_health_checker, Health)

    Application.put_env(:bot_army_llm, :node_reservation_http, fn url ->
      {:ok,
       %{
         "models" => [
           %{"name" => @qwen4, "size" => round(37.0 * @gib)},
           %{"name" => "m-mini", "size" => round(12.7 * @gib)},
           %{"name" => "m-small", "size" => round(3.3 * @gib)}
         ]
       }}
      |> tap(fn _ -> url end)
    end)

    NodeReservation.reset()

    on_exit(fn ->
      System.delete_env("LOCAL_OLLAMA_MODELS")
      Application.delete_env(:bot_army_llm, :ollama_health_checker)
      Application.delete_env(:bot_army_llm, :node_reservation_http)
      NodeReservation.reset()
    end)

    :ok
  end

  test "an oversized model for a reserved node is refused with the lease's sentence" do
    assert {:ok, _lease} = NodeReservation.reserve("mini", model: @qwen4, by: "agent:test")

    # The chain reports `:no_providers_available` for any refusal in it — a load
    # bearing contract (`llm_capacity_error?/1` treats it as capacity), so the
    # reason is not the return value. It is the log line an operator reads.
    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, :no_providers_available} =
                 BotArmyLlm.LlmClient.complete("hi", source: :local_ollama, model: "m-mini")
      end)

    assert log =~ "mini is reserved for #{@qwen4}"
    assert log =~ "m-mini is 12.7 GiB"
    assert log =~ "make llm-node-release NODE=mini"
  end

  test "a model that fits beside the lease passes the gate" do
    assert {:ok, _lease} = NodeReservation.reserve("mini", model: @qwen4)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, _reason} =
                 BotArmyLlm.LlmClient.complete("hi", source: :local_ollama, model: "m-small")
      end)

    # It reached the provider: the node resolved, the gate let it through, and the
    # request then died on a hostname that does not exist.
    assert log =~ "[LocalOllama] m-small on mini"
    refute log =~ "is reserved for"
  end
end
