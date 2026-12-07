defmodule BotArmyLlm.TriageModeDoorTest do
  use ExUnit.Case, async: true
  @moduletag :nats

  alias BotArmyLlm.NATS.Consumer

  defp pinner(test) do
    fn mode ->
      send(test, {:pinned, mode})
      :ok
    end
  end

  defp status(pin), do: fn -> %{mode: pin || :cloud, pin: pin, depth: 0} end

  test "llm.triage.mode is advertised and subscribed" do
    assert "llm.triage.mode" in Consumer.advertised_subjects()
    assert "llm.triage.mode" in Consumer.subscription_subjects()
  end

  test "mode triage pins the queue and answers the status it now has" do
    reply =
      Consumer.triage_mode_response(
        %{"event_id" => "e1", "payload" => %{"mode" => "triage"}},
        pinner(self()),
        status(:triage)
      )

    assert_received {:pinned, :triage}
    assert reply["event"] == "llm.triage.mode.response"
    assert reply["event_id"] == "e1"
    assert reply["payload"]["ok"] == true
    assert reply["payload"]["pin"] == "triage"
    assert reply["payload"]["mode"] == "triage"
  end

  test "mode auto clears the pin, and the answer says there is none" do
    reply =
      Consumer.triage_mode_response(
        %{"payload" => %{"mode" => "auto"}},
        pinner(self()),
        status(nil)
      )

    assert_received {:pinned, :auto}
    assert reply["payload"]["ok"] == true
    assert reply["payload"]["pin"] == nil
  end

  test "a bare payload, without the envelope, is read too" do
    Consumer.triage_mode_response(%{"mode" => "cloud"}, pinner(self()), status(:cloud))
    assert_received {:pinned, :cloud}
  end

  test "a mode that is not one of cloud, triage, auto is refused and pins nothing" do
    for bad <- ["sideways", "", nil, 7, "TRIAGE "] do
      reply =
        Consumer.triage_mode_response(
          %{"payload" => %{"mode" => bad}},
          pinner(self()),
          status(nil)
        )

      assert reply["payload"]["ok"] == false
      assert reply["payload"]["error"] =~ "mode must be one of"
    end

    refute_received {:pinned, _}
  end

  test "a request with no mode only reads: nothing is pinned, the status comes back" do
    reply = Consumer.triage_mode_response(%{"payload" => %{}}, pinner(self()), status(:triage))

    refute_received {:pinned, _}
    assert reply["payload"]["ok"] == true
    assert reply["payload"]["pin"] == "triage"
  end

  test "a queue that is not running answers running: false and pins nothing" do
    reply =
      Consumer.triage_mode_response(
        %{"payload" => %{"mode" => "triage"}},
        pinner(self()),
        fn -> nil end
      )

    refute_received {:pinned, _}
    assert reply["payload"]["ok"] == false
    assert reply["payload"]["running"] == false
  end
end
