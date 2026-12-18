defmodule BotArmyLlm.UsageReportDeclinedTest do
  use ExUnit.Case, async: true
  @moduletag :core

  alias BotArmyLlm.NATS.Consumer
  alias BotArmyLlm.UsageReport

  defp row(outcome, opts \\ []) do
    %{
      outcome: outcome,
      provider: Keyword.get(opts, :provider, "ollama"),
      source: Keyword.get(opts, :source, "nats:llm.request.chat"),
      error_type: Keyword.get(opts, :error_type),
      latency_ms: Keyword.get(opts, :latency_ms, 100),
      tokens_input: 0,
      tokens_output: 0,
      estimated_cost_usd: 0.0
    }
  end

  describe "declined rows" do
    test "are counted on their own and kept out of the calls, rates and per-provider stats" do
      rows = [
        row("success"),
        row("error", provider: "unknown", error_type: "no_providers_available"),
        row("declined", provider: "none", source: "nats:llm.request.chat"),
        row("declined", provider: "none", source: "nats:pi-go.llm.request.chat.background")
      ]

      summary = UsageReport.summarize(rows)

      assert summary.total_calls == 2
      assert summary.total_declined == 2

      assert summary.declined_by_source == %{
               "nats:llm.request.chat" => 1,
               "nats:pi-go.llm.request.chat.background" => 1
             }

      refute Map.has_key?(summary.by_provider, "none")
      assert summary.by_provider["ollama"].success_rate == 1.0
      assert summary.by_source["nats:llm.request.chat"].calls == 2
    end

    test "a window with none reports zero, not a missing key" do
      summary = UsageReport.summarize([row("success")])
      assert summary.total_declined == 0
      assert summary.declined_by_source == %{}
    end
  end

  describe "declined_usage/2" do
    test "names the request, the door and why, and claims no provider or model ran" do
      attrs = Consumer.declined_usage(%{"request_id" => "req-1"}, "llm.request.chat")

      assert attrs["event_id"] == "req-1"
      assert attrs["source"] == "nats:llm.request.chat"
      assert attrs["outcome"] == "declined"
      assert attrs["error_type"] == "no_provider_here"
      assert attrs["provider"] == "none" and attrs["model"] == "none"
    end

    test "a request without an id still gets a row" do
      attrs = Consumer.declined_usage(%{}, "llm.request.chat")
      assert is_binary(attrs["event_id"]) and attrs["event_id"] != ""
    end

    test "the row passes the schema's own changeset" do
      changeset =
        "llm.request.chat"
        |> then(&Consumer.declined_usage(%{"request_id" => "req-2"}, &1))
        |> BotArmyLlm.Schemas.TokenUsage.changeset()

      assert changeset.valid?
    end
  end
end
