defmodule BotArmyLlm.UsageReport do
  @moduledoc """
  Aggregation for `token_usage` rows: the numbers a weekly scorecard needs.

  This module is pure on purpose. The door that answers `llm.usage.query` reads
  rows; the arithmetic that turns them into a success rate and a latency
  percentile lives here, where a test can assert it without a database.

  ## What "success rate" means, and what it does not

  `outcome` was added on 2026-12-11. Rows written before it have `outcome: nil`
  and mean "recorded before outcomes existed" — they are **not** successes and
  not failures. So:

    * `success_rate` is computed over rows that carry an outcome (`successes +
      errors`), and is `nil` when no row in the window does.
    * `outcome_unknown` counts the rest, so a report can say what share of the
      window it actually measured instead of printing a rate over a guess.

  `declined` rows (2026-12-18) are chat requests this node left unanswered because no provider
  here could serve them, so a peer could. They are not calls this node made: they are left out of
  every count above and reported as `total_declined` and `declined_by_source`.

  `latency_p50_ms` / `latency_p95_ms` are nearest-rank over the window's non-nil
  `latency_ms` values, and `latency_samples` is how many rows that was.
  """

  @doc """
  Summarise rows into the `llm.usage.query` payload shape.

  Accepts anything with the `token_usage` fields as struct or map keys; rows are
  grouped by `provider` and by `source`.
  """
  def summarize(rows) when is_list(rows) do
    # A declined row is a request this node left for a peer: not a call it made, so it stays out
    # of the calls, the rates and the per-provider stats, and is reported on its own.
    {declined, rows} = Enum.split_with(rows, fn row -> get(row, :outcome) == "declined" end)

    %{
      total_declined: length(declined),
      declined_by_source: declined |> Enum.frequencies_by(&(get(&1, :source) || "unknown")),
      total_calls: length(rows),
      total_tokens_in: sum(rows, :tokens_input),
      total_tokens_out: sum(rows, :tokens_output),
      total_cost_usd: round6(sum(rows, :estimated_cost_usd)),
      total_successes: count_outcome(rows, "success"),
      total_errors: count_outcome(rows, "error"),
      total_outcome_unknown: count_outcome(rows, nil),
      by_provider: by_field(rows, :provider, nil_label: "unknown"),
      by_source: by_field(rows, :source, drop_nil: true)
    }
  end

  @doc """
  Per-provider stats. `opts[:drop_nil]` drops rows whose grouping field is nil
  (a source may legitimately be absent; a provider may not).
  """
  def by_field(rows, field, opts \\ []) do
    rows
    |> Enum.reject(fn row -> Keyword.get(opts, :drop_nil, false) and is_nil(get(row, field)) end)
    |> Enum.group_by(fn row -> get(row, field) || Keyword.get(opts, :nil_label, "unknown") end)
    |> Map.new(fn {key, group} -> {key, stats(group)} end)
  end

  @doc "One group's stats."
  def stats(rows) do
    successes = count_outcome(rows, "success")
    errors = count_outcome(rows, "error")
    unknown = count_outcome(rows, nil)
    measured = successes + errors
    latencies = rows |> Enum.map(&get(&1, :latency_ms)) |> Enum.reject(&is_nil/1) |> Enum.sort()

    %{
      calls: length(rows),
      successes: successes,
      errors: errors,
      outcome_unknown: unknown,
      success_rate: if(measured > 0, do: Float.round(successes / measured, 6)),
      error_types:
        rows
        |> Enum.filter(fn row -> get(row, :outcome) == "error" end)
        |> Enum.frequencies_by(fn row -> get(row, :error_type) || "unspecified" end),
      tokens_in: sum(rows, :tokens_input),
      tokens_out: sum(rows, :tokens_output),
      cost_usd: round6(sum(rows, :estimated_cost_usd)),
      latency_samples: length(latencies),
      latency_avg_ms: average(latencies),
      latency_p50_ms: percentile(latencies, 50),
      latency_p95_ms: percentile(latencies, 95)
    }
  end

  @doc """
  Nearest-rank percentile over an **already sorted** list.

  Nearest-rank rather than interpolated: with a handful of samples a p95 that
  invents a value between two real ones invites a threshold conversation about
  a number no request produced.
  """
  def percentile([], _pct), do: nil

  def percentile(sorted, pct) when is_list(sorted) and is_number(pct) do
    count = length(sorted)
    rank = max(1, ceil(pct / 100 * count))
    Enum.at(sorted, min(rank, count) - 1)
  end

  defp average([]), do: nil
  defp average(values), do: Float.round(Enum.sum(values) / length(values), 1)

  defp count_outcome(rows, nil), do: Enum.count(rows, fn row -> is_nil(get(row, :outcome)) end)
  defp count_outcome(rows, value), do: Enum.count(rows, fn row -> get(row, :outcome) == value end)

  defp sum(rows, field) do
    Enum.reduce(rows, 0, fn row, acc -> (get(row, field) || 0) + acc end)
  end

  defp round6(nil), do: 0.0
  defp round6(value) when is_number(value), do: Float.round(value * 1.0, 6)

  defp get(%{} = row, field), do: Map.get(row, field)
end
