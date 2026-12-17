defmodule BotArmyLlm.Contribution do
  @moduledoc """
  The work each host did for the fleet, per day: embeddings and reranks it served, the
  texts and tokens in them, and the time it spent serving them.

  It is a contribution count, not a league table. The Nova embeds at a quarter of the
  Deck's rate and that is fine: every embedding it served is one the rest of the fleet
  did not have to.

  Requests are counted in memory and written to `llm_contributions` once a minute, one
  upsert per (day, host, kind), not one write per request. Only successful work counts.
  Counting starts with llm 0.20.6, with no backfill: nothing before it recorded which
  host answered.
  """

  use GenServer

  import Ecto.Query

  require Logger

  @kinds ~w(embed rerank)
  @flush_ms 60_000
  @name_timeout_ms 300

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Count one successful request served by the host at `url`. Never blocks the caller."
  def record(url, kind, items, tokens, busy_ms, server \\ __MODULE__)
      when kind in @kinds and is_binary(url) do
    GenServer.cast(
      server,
      {:record, host(url), kind, items, if(is_integer(tokens), do: tokens, else: 0), busy_ms}
    )
  end

  @doc "Write the pending counts now (tests, and shutdown)."
  def flush(server \\ __MODULE__), do: GenServer.call(server, :flush)

  @doc "`host:port` from a URL: the key a host's work is counted under."
  def host(url) do
    case URI.parse(url) do
      %URI{host: host, port: port} when is_binary(host) and host != "" -> "#{host}:#{port}"
      _ -> url
    end
  end

  @doc """
  Totals per host and kind over the last `days` days (today included), with the first
  day counting began. Each row carries `name`, the host's reverse-DNS short name when
  one resolves quickly, else the address.
  """
  def totals(days, repo \\ BotArmyLlm.Repo) when is_integer(days) and days > 0 do
    since = Date.add(Date.utc_today(), -(days - 1))

    rows =
      from(c in "llm_contributions",
        where: c.day >= type(^since, :date),
        group_by: [c.host, c.kind],
        order_by: [c.kind, desc: sum(c.items)],
        select: %{
          host: c.host,
          kind: c.kind,
          requests: type(sum(c.requests), :integer),
          items: type(sum(c.items), :integer),
          tokens: type(sum(c.tokens), :integer),
          busy_ms: type(sum(c.busy_ms), :integer)
        }
      )
      |> repo.all()
      |> Enum.map(&Map.put(&1, :name, name(&1.host)))

    first_day = repo.one(from(c in "llm_contributions", select: min(c.day)))

    %{since: since, until: Date.utc_today(), counting_since: first_day, rows: rows}
  end

  @doc false
  def name(host_port) do
    host = host_port |> String.split(":") |> hd()

    case host do
      local when local in ["localhost", "127.0.0.1"] ->
        {:ok, hostname} = :inet.gethostname()
        to_string(hostname)

      _ ->
        reverse_lookup(host) || host
    end
  end

  defp reverse_lookup(host) do
    with {:ok, ip} <- :inet.parse_address(String.to_charlist(host)),
         task = Task.async(fn -> :inet.gethostbyaddr(ip) end),
         {:ok, {:ok, {:hostent, fqdn, _, _, _, _}}} <-
           Task.yield(task, @name_timeout_ms) || Task.shutdown(task, :brutal_kill) do
      fqdn |> to_string() |> String.split(".") |> hd()
    else
      _ -> nil
    end
  end

  # GenServer

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    sink = Keyword.get(opts, :sink, &upsert/1)
    flush_ms = Keyword.get(opts, :flush_ms, @flush_ms)
    schedule(flush_ms)
    {:ok, %{pending: %{}, sink: sink, flush_ms: flush_ms}}
  end

  @impl true
  def handle_cast({:record, host, kind, items, tokens, busy_ms}, state) do
    key = {Date.utc_today(), host, kind}
    add = %{requests: 1, items: items, tokens: tokens, busy_ms: busy_ms}
    pending = Map.update(state.pending, key, add, &merge(&1, add))
    {:noreply, %{state | pending: pending}}
  end

  @impl true
  def handle_call(:flush, _from, state) do
    {:reply, :ok, write(state)}
  end

  @impl true
  def handle_info(:flush, state) do
    schedule(state.flush_ms)
    {:noreply, write(state)}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state), do: write(state)

  defp write(%{pending: pending} = state) when map_size(pending) == 0, do: state

  defp write(state) do
    case safe_sink(state.sink, state.pending) do
      :ok ->
        %{state | pending: %{}}

      {:error, reason} ->
        # Keep the counts and try again next minute; a database blip must not erase work.
        Logger.warning("[Contribution] flush failed, keeping counts: #{inspect(reason)}")
        state
    end
  end

  defp safe_sink(sink, pending) do
    case sink.(pending) do
      :ok -> :ok
      {:error, reason} -> {:error, reason}
      other -> {:error, {:unexpected, other}}
    end
  rescue
    error -> {:error, Exception.message(error)}
  end

  defp merge(a, b), do: Map.merge(a, b, fn _k, x, y -> x + y end)

  defp schedule(ms), do: Process.send_after(self(), :flush, ms)

  @doc false
  def upsert(pending, repo \\ BotArmyLlm.Repo) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    entries =
      Enum.map(pending, fn {{day, host, kind}, counts} ->
        Map.merge(counts, %{day: day, host: host, kind: kind, updated_at: now})
      end)

    on_conflict =
      from(c in "llm_contributions",
        update: [
          set: [
            requests: fragment("? + EXCLUDED.requests", c.requests),
            items: fragment("? + EXCLUDED.items", c.items),
            tokens: fragment("? + EXCLUDED.tokens", c.tokens),
            busy_ms: fragment("? + EXCLUDED.busy_ms", c.busy_ms),
            updated_at: fragment("EXCLUDED.updated_at")
          ]
        ]
      )

    repo.insert_all("llm_contributions", entries,
      on_conflict: on_conflict,
      conflict_target: [:day, :host, :kind]
    )

    :ok
  end
end
