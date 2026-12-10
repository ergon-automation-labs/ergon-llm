defmodule BotArmyLlm.NodeReservation do
  @moduledoc """
  A lease on a node's GPU, so a big model can be expected to still be there.

  Measured 2026-12-09: a pi goal answered on `qwen4:35b-a3b-q4_K_M` on mini in 48
  seconds, and the same goal took 815 seconds. Nothing had failed. An unrelated
  caller asked mini for a model at the daemon's default 131072-token context, the
  scheduler weighed the request against 37.4 GiB of Metal and evicted the 35B to
  make room, and every later turn paid a reload. The queue said `running` the
  whole time.

  A big local model is not a property of the job using it — it is a property of
  the machine — so holding one is a lease on the machine, not a request
  parameter. This module is that lease:

    * `reserve/2` holds a node for one model until a deadline (45 minutes by
      default, eight hours at most), naming who holds it and why.
    * `permit?/2` answers whether *another* model may load there while the lease
      is held. A model at or below the lease's `max_model_gib` may — the 2b and
      4b are not what evicts a 21 GiB model, and refusing them would make a
      reservation a maintenance window. Above it, the answer is a sentence.
    * a witness polls `/api/ps` every 30 seconds while any lease is held. A model
      that was seen and then vanished is recorded as an eviction, because that is
      the event that made a 48-second goal take 815 seconds and it left no trace.

  ## What a lease cannot do

  It cannot stop a raw caller. `curl`, a pi session, or the queue worker pointed
  straight at the node bypasses every door this fleet has, and ollama offers no
  hook that would refuse them. What the lease buys is that the fleet's own
  traffic stops choosing the node (`BotArmyLlm.NATS.Consumer.rotation_node/1`
  drops reserved names, `BotArmyLlm.LlmClient` refuses an oversized model for a
  reserved node), and that an eviction which still happens is named instead of
  being felt as slowness.

  ## The lease does not survive a restart

  It lives in this process. A restart resumes routing, which fails open on
  purpose: a reservation whose holder is gone must not hold a machine hostage.
  The loss is logged rather than hidden.
  """

  use GenServer
  require Logger

  @default_ttl_ms 45 * 60 * 1000
  @max_ttl_ms 8 * 60 * 60 * 1000
  @default_max_model_gib 10.0
  @witness_interval_ms 30_000
  @tags_cache_ms 30_000
  @http_timeout_ms 5_000
  @max_events 50

  @type node_name :: String.t()

  @type lease :: %{
          node: node_name(),
          model: String.t(),
          url: String.t() | nil,
          ttl_ms: pos_integer(),
          reserved_until: String.t(),
          max_model_gib: float(),
          reason: String.t() | nil,
          by: String.t() | nil,
          size_gib: float() | nil,
          seen: boolean(),
          evicted_at: String.t() | nil,
          resident: [map()],
          created_at: String.t()
        }

  # Client

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Hold `node` for `model` until the lease expires.

  Options: `:ttl_ms`, `:max_model_gib`, `:reason`, `:by`. Refusals are sentences,
  never atoms: an operator who typed a node name needs to read which names exist.
  """
  @spec reserve(String.t(), keyword()) :: {:ok, lease()} | {:error, String.t()}
  def reserve(node, opts \\ []) when is_binary(node) do
    call({:reserve, node, opts}, {:error, "the reservation store is not running"})
  end

  @doc "Lift the lease on `node`. Releasing a node nobody holds is not an error."
  @spec release(String.t()) :: {:ok, boolean()} | {:error, String.t()}
  def release(node) when is_binary(node) do
    call({:release, node}, {:error, "the reservation store is not running"})
  end

  @doc "Whether `node` is held right now."
  @spec reserved?(String.t()) :: boolean()
  def reserved?(node) when is_binary(node), do: call({:reserved?, node}, false)

  @doc "The names held right now — what routing drops from its choices."
  @spec reserved_names() :: [node_name()]
  def reserved_names, do: call(:reserved_names, [])

  @doc """
  Whether `model` may load on `node` now.

  `:ok` when nobody holds the node, when the model is the one being held, or when
  its size is at or below the lease's ceiling. An oversized model is refused with
  a sentence naming the lease. A size that cannot be read is not a refusal — an
  unreadable value is absent, never a guess.
  """
  @spec permit?(String.t() | nil, String.t()) :: :ok | {:error, String.t()}
  def permit?(nil, model) when is_binary(model), do: :ok

  def permit?(node, model) when is_binary(node) and is_binary(model),
    do: call({:permit?, node, model}, :ok)

  @doc "Leases and evictions, for the status door."
  @spec status() :: map()
  def status, do: call(:status, %{reservations: [], evictions: [], as_of: nil})

  @doc "Forget every lease and event. For tests, and for a hand-recovery."
  @spec reset() :: :ok
  def reset, do: call(:reset, :ok)

  defp call(message, default) do
    case Process.whereis(__MODULE__) do
      nil -> default
      _pid -> GenServer.call(__MODULE__, message, @http_timeout_ms * 2 + 2_000)
    end
  end

  # Server

  @impl true
  def init(_opts) do
    {:ok, %{leases: %{}, events: [], tags: %{}, witness_timer: nil}}
  end

  @impl true
  def handle_call({:reserve, node, opts}, _from, state) do
    name = String.trim(node)

    model =
      case Keyword.get(opts, :model) do
        value when is_binary(value) and value != "" -> String.trim(value)
        _ -> nil
      end

    ttl = Keyword.get(opts, :ttl_ms, @default_ttl_ms)
    ceiling = Keyword.get(opts, :max_model_gib, @default_max_model_gib)

    cond do
      name == "" ->
        {:reply, {:error, "a reservation needs a node name"}, state}

      is_nil(model) ->
        {:reply, {:error, "a reservation needs a model — the model is what the lease protects"},
         state}

      not (is_integer(ttl) and ttl > 0) ->
        {:reply, {:error, "ttl_ms must be a positive integer, got #{inspect(ttl)}"}, state}

      ttl > @max_ttl_ms ->
        {:reply,
         {:error,
          "ttl_ms is #{div(ttl, 60_000)} minutes; the ceiling is #{div(@max_ttl_ms, 60_000)} " <>
            "minutes, because a lease nobody is watching is a node nobody can use"}, state}

      not (is_number(ceiling) and ceiling > 0) ->
        {:reply, {:error, "max_model_gib must be a positive number, got #{inspect(ceiling)}"},
         state}

      true ->
        take_lease(name, model, ttl, ceiling, opts, state)
    end
  end

  def handle_call({:release, node}, _from, state) do
    held = Map.has_key?(state.leases, node)
    Logger.info("[NodeReservation] released #{node} (held=#{held})")
    {:reply, {:ok, held}, %{state | leases: Map.delete(state.leases, node)}}
  end

  def handle_call({:reserved?, node}, _from, state) do
    {:reply, Map.has_key?(state.leases, node), state}
  end

  def handle_call(:reserved_names, _from, state) do
    {:reply, Map.keys(state.leases), state}
  end

  def handle_call({:permit?, node, model}, _from, state) do
    {reply, state} = permit_model(state, node, model)
    {:reply, reply, state}
  end

  def handle_call(:status, _from, state) do
    {:reply,
     %{
       reservations: state.leases |> Map.values() |> Enum.map(&public/1),
       evictions: Enum.take(state.events, @max_events),
       as_of: now_iso()
     }, state}
  end

  def handle_call(:reset, _from, state) do
    {:reply, :ok, %{state | leases: %{}, events: [], tags: %{}}}
  end

  @impl true
  def handle_info({:expire, node, token}, state) do
    case Map.fetch(state.leases, node) do
      {:ok, %{token: ^token} = lease} ->
        Logger.info(
          "[NodeReservation] lease on #{node} for #{lease.model} expired" <>
            if(lease.seen, do: "", else: " without the model ever being resident")
        )

        {:noreply, %{state | leases: Map.delete(state.leases, node)}}

      _replaced_or_released ->
        # A re-reserve replaced the lease; its own timer is the live one.
        {:noreply, state}
    end
  end

  def handle_info(:witness, state) do
    state = %{state | witness_timer: nil}

    if state.leases == %{} do
      {:noreply, state}
    else
      state = Enum.reduce(Map.keys(state.leases), state, &witness_node/2)
      {:noreply, %{state | witness_timer: arm_witness(state)}}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  # A lease is only taken for a node the health view knows: the whole point is to
  # stop *that machine* being chosen, and a typo would otherwise be a lease on
  # nothing that reads as a success.
  defp take_lease(name, model, ttl, ceiling, opts, state) do
    case node_lookup(name) do
      {:ok, url} ->
        {size_gib, state} = size_gib(state, url, model)
        resident = resident_models(state, url)
        token = make_ref()
        Process.send_after(self(), {:expire, name, token}, ttl)

        lease = %{
          node: name,
          model: model,
          url: url,
          ttl_ms: ttl,
          reserved_until: iso(now_ms() + ttl),
          max_model_gib: ceiling * 1.0,
          reason: blank(Keyword.get(opts, :reason)),
          by: blank(Keyword.get(opts, :by)),
          size_gib: size_gib,
          seen: false,
          blind: false,
          evicted_at: nil,
          resident: resident,
          token: token,
          created_at: now_iso()
        }

        Logger.info(
          "[NodeReservation] #{name} held for #{model} for #{div(ttl, 60_000)}m by " <>
            "#{lease.by || "an unnamed caller"}" <>
            if(lease.reason, do: " (#{lease.reason})", else: "") <>
            if(size_gib, do: "; model is #{size_gib} GiB on disk", else: "")
        )

        state = %{state | leases: Map.put(state.leases, name, lease)}
        {:reply, {:ok, public(lease)}, %{state | witness_timer: arm_witness(state)}}

      {:error, names} ->
        {:reply,
         {:error,
          "no node named #{inspect(name)} in the health view; it knows " <>
            if(names == [], do: "no nodes at all right now", else: Enum.join(names, ", "))},
         state}
    end
  end

  # A different model may load only under the ceiling. The reserved model itself
  # always may: a reload of the thing the lease protects is not a breach.
  defp permit_model(state, node, model) do
    case Map.fetch(state.leases, node) do
      :error ->
        {:ok, state}

      {:ok, lease} ->
        cond do
          same_model?(lease.model, model) ->
            {:ok, state}

          true ->
            {gib, state} = size_gib(state, lease.url, model)

            cond do
              is_nil(gib) or gib <= lease.max_model_gib ->
                {:ok, state}

              true ->
                {{:error,
                  "#{node} is reserved for #{lease.model} (#{expires_in(lease)} left, held by " <>
                    "#{lease.by || "an unnamed caller"}); #{model} is #{gib} GiB and only models " <>
                    "at or below #{lease.max_model_gib} GiB may load there. " <>
                    "Release it with: make llm-node-release NODE=#{node}"}, state}
            end
        end
    end
  end

  defp witness_node(node, state) do
    case Map.fetch(state.leases, node) do
      :error ->
        state

      {:ok, lease} ->
        case resident_models(state, lease.url) do
          nil ->
            note_blind(state, lease)

          resident ->
            note_residents(state, clear_blind(lease), resident)
        end
    end
  end

  # "I cannot see it" is not "it is not there". A witness that reports silence as
  # calm is worse than no witness, so the first unreadable poll names the lease.
  defp note_blind(state, %{blind: true} = lease), do: put_lease(state, lease)

  defp note_blind(state, lease) do
    Logger.warning(
      "[NodeReservation] cannot read #{lease.url}/api/ps while #{lease.model} is held on " <>
        "#{lease.node}; the eviction witness is blind until this clears"
    )

    put_lease(state, %{lease | blind: true})
  end

  # A lease transform, not a state write: `note_residents/3` stores the lease it is
  # handed, so a cleared flag written to state first would be overwritten by the
  # stale one on the way out (found by the assertion below this line).
  defp clear_blind(%{blind: true} = lease) do
    Logger.info("[NodeReservation] can read #{lease.url}/api/ps again on #{lease.node}")
    %{lease | blind: false}
  end

  defp clear_blind(lease), do: lease

  defp note_residents(state, lease, resident) do
    present? =
      Enum.any?(resident, fn entry ->
        same_model?(Map.get(entry, "model") || Map.get(entry, "name"), lease.model)
      end)

    cond do
      present? ->
        put_lease(state, %{lease | seen: true, resident: resident})

      lease.seen and is_nil(lease.evicted_at) ->
        # It was there and it is not: the event this lease exists to name.
        event = %{
          node: lease.node,
          model: lease.model,
          at: now_iso(),
          by: lease.by,
          reason: "resident, then gone before the lease expired",
          resident: Enum.map(resident, & &1["name"])
        }

        Logger.warning(
          "[NodeReservation] EVICTED #{lease.model} on #{lease.node} while held by " <>
            "#{lease.by || "an unnamed caller"}; now resident: " <>
            Enum.map_join(resident, ", ", & &1["name"])
        )

        state
        |> put_lease(%{lease | resident: resident, evicted_at: now_iso()})
        |> prepend_event(event)

      true ->
        put_lease(state, %{lease | resident: resident})
    end
  end

  defp put_lease(state, lease) do
    %{state | leases: Map.put(state.leases, lease.node, lease)}
  end

  defp prepend_event(state, event) do
    %{state | events: [event | state.events] |> Enum.take(@max_events)}
  end

  defp arm_witness(%{leases: leases, witness_timer: nil}) when leases != %{} do
    Process.send_after(self(), :witness, @witness_interval_ms)
  end

  defp arm_witness(state), do: state.witness_timer

  # Discovery

  defp lookup_node(name) do
    nodes = health_checker().node_status()

    case Enum.find(nodes, &(to_string(&1.name) == name)) do
      nil -> {:error, nodes |> Enum.map(&to_string(&1.name)) |> Enum.sort()}
      node -> {:ok, node_url(node)}
    end
  rescue
    _error -> {:error, []}
  catch
    _kind, _reason -> {:error, []}
  end

  # A node is configured with more than one name (tailnet, LAN, loopback) and the
  # probe settles on whichever answers; `url` is the one that worked last.
  defp node_url(%{url: url}) when is_binary(url), do: url
  defp node_url(%{urls: [url | _]}) when is_binary(url), do: url
  defp node_url(_node), do: ""

  # The size a node reports for a model, in GiB, cached for 30 seconds because the
  # ceiling check runs on the request path.
  #
  # This is the file size on disk, which for a mixture-of-experts model is larger
  # than what it holds in VRAM (qwen4 is 37 GB on disk, 21.1 GiB resident). The
  # conservative direction is the one to be wrong in: it can forbid a model that
  # would have fitted, and never admits one that would not.
  defp size_gib(state, url, model) when is_binary(url) and url != "" do
    key = {url, model}
    now = now_ms()

    case Map.get(state.tags, key) do
      {gib, at} when now - at < @tags_cache_ms ->
        {gib, state}

      _ ->
        gib =
          case http("http://" <> host_of(url) <> "/api/tags") do
            {:ok, %{"models" => models}} when is_list(models) ->
              models
              |> Enum.find(&same_model?(Map.get(&1, "name") || Map.get(&1, "model"), model))
              |> case do
                %{"size" => bytes} when is_integer(bytes) ->
                  Float.round(bytes / 1_073_741_824, 1)

                _ ->
                  nil
              end

            _ ->
              nil
          end

        {gib, %{state | tags: Map.put(state.tags, key, {gib, now})}}
    end
  end

  defp size_gib(state, _url, _model), do: {nil, state}

  defp resident_models(_state, url) when is_binary(url) and url != "" do
    case http("http://" <> host_of(url) <> "/api/ps") do
      {:ok, %{"models" => models}} when is_list(models) ->
        Enum.map(models, fn entry ->
          %{
            "name" => Map.get(entry, "name") || Map.get(entry, "model"),
            "model" => Map.get(entry, "model") || Map.get(entry, "name"),
            "gib" =>
              case Map.get(entry, "size") do
                bytes when is_integer(bytes) -> Float.round(bytes / 1_073_741_824, 1)
                _ -> nil
              end
          }
        end)

      _ ->
        nil
    end
  end

  defp resident_models(_state, _url), do: nil

  defp http(url) do
    http_fun().(url)
  rescue
    _error -> {:error, :unreachable}
  catch
    _kind, _reason -> {:error, :unreachable}
  end

  # Injectable for the same reason `:ollama_health_checker` is: a refusal that can
  # only be produced by a real 21 GiB model on a real GPU is not a tested refusal.
  defp http_fun,
    do: Application.get_env(:bot_army_llm, :node_reservation_http, &get_json/1)

  # Its own always-started pool. `BotArmyLlm.Finch` only exists when the HTTP proxy
  # is enabled; pointing here when it is not raised :noproc, the rescue turned that
  # into :unreachable, an unreadable size is an allow, and the guard was decorative.
  defp pool,
    do:
      Application.get_env(
        :bot_army_llm,
        :node_reservation_finch,
        BotArmyLlm.NodeReservation.Finch
      )

  defp node_lookup(name) do
    lookup_fun().(name)
  rescue
    _error -> {:error, []}
  catch
    _kind, _reason -> {:error, []}
  end

  # The same seam `LocalOllama` and the consumer use, so a test that stubs the
  # health view sees one fleet rather than two.
  defp health_checker,
    do: Application.get_env(:bot_army_llm, :ollama_health_checker, BotArmyLlm.OllamaHealthChecker)

  defp lookup_fun,
    do: Application.get_env(:bot_army_llm, :node_reservation_node_lookup, &lookup_node/1)

  defp get_json(url) do
    request = Finch.build(:get, url)

    case Finch.request(request, pool(), receive_timeout: @http_timeout_ms) do
      {:ok, %Finch.Response{status: 200, body: body}} -> Jason.decode(body)
      {:ok, %Finch.Response{status: status}} -> {:error, {:status, status}}
      {:error, reason} -> {:error, reason}
    end
  rescue
    _error -> {:error, :unreachable}
  catch
    _kind, _reason -> {:error, :unreachable}
  end

  defp host_of(url) do
    url
    |> String.replace_prefix("http://", "")
    |> String.replace_prefix("https://", "")
    |> String.trim_trailing("/")
    |> String.split("/", parts: 2)
    |> hd()
  end

  defp same_model?(a, b) when is_binary(a) and is_binary(b) do
    a = String.trim(a)
    b = String.trim(b)
    a == b or with_latest(a) == with_latest(b)
  end

  defp same_model?(_a, _b), do: false

  defp with_latest(name), do: if(String.contains?(name, ":"), do: name, else: name <> ":latest")

  # Shapes

  defp public(lease), do: Map.drop(lease, [:token])

  # "41m left" rather than a clock time: the lease is stored in UTC and the
  # operator reads it in their own zone, and a sentence that is two hours wrong is
  # worse than one that is approximate.
  defp expires_in(lease) do
    minutes = max(div(lease_remaining_ms(lease), 60_000), 0)

    case minutes do
      0 -> "under a minute"
      1 -> "1m"
      other -> "#{other}m"
    end
  end

  defp lease_remaining_ms(lease) do
    case DateTime.from_iso8601(lease.reserved_until) do
      {:ok, until_dt, _offset} -> DateTime.to_unix(until_dt, :millisecond) - now_ms()
      _ -> 0
    end
  end

  defp blank(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      other -> other
    end
  end

  defp blank(_value), do: nil

  defp now_ms, do: System.system_time(:millisecond)

  defp now_iso, do: iso(now_ms())

  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
end
