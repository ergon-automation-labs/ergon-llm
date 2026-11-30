defmodule BotArmyLlm.NodeQueue do
  @moduledoc """
  Two generations per Ollama node, and a bounded wait behind them.

  `OllamaHealthChecker` decides *which* node can take work. This decides *how
  much* work a node is already holding. They are different questions, and the
  second one is about hardware: a node has one GPU, so concurrent generations
  share it and each one slows down.

  Measured 2026-10-01: a three-word uncensored job sat `pending` for over ten
  minutes while local nodes were loaded, cloud-routed work finished in three
  seconds, and nothing anywhere bounded how many jobs could land on one node.
  This is that bound.

  ## Why two and not one

  One slot was right for a single-GPU box serving a 27B model, and wrong once the
  models got small enough to fit twice. Measured 2026-11-30 on mini, two
  concurrent 150-token 9B turns: **10.7 s / 10.8 s** against **3.5 s / 4.5 s**
  solo — each turn ~2.4x slower, and more than twice the work done per second.
  The window is symmetric, which is what proves real overlap (an asymmetric pair
  would have been queueing).

  Two is matched to the daemon's own `OLLAMA_NUM_PARALLEL=2`, not chosen for
  throughput: a proxy limit above the daemon's slots asks ollama to queue inside
  a process that answers no health probe, which is how a busy node came to look
  broken. Three was tried and reverted — see the plist comments for the numbers.

  Nothing here overrides the daemon. A generation on a wedged runner holds its
  slot until the caller gives up (`max_wait_ms`), which is why the probe now asks
  this queue whether a timeout means *busy* (see `busy?/1`).

  ## The rule

    * a node runs `OLLAMA_NODE_MAX_CONCURRENCY` jobs at once (code default 1;
      both pillars set 2 to match the daemon's slots)
    * at most `OLLAMA_NODE_MAX_WAITING` more jobs wait behind them (default 2),
      first in first out
    * a job that waits longer than `OLLAMA_NODE_MAX_WAIT_MS` (default 600_000 —
      ten minutes, deliberately *inside* the 900 s a caller will poll before
      giving up) is told it timed out instead of waiting forever
    * a job arriving when the node is saturated and the wait list is full is
      refused with `{:error, :queue_full}`

  The refusal is the point. An unbounded queue is indistinguishable from a hang,
  which is the failure this module exists to remove.

  ## Pausing is not stopping

  An operator can pause local generation for a bounded time — the lever is
  separate from `army-halt`, because a busy GPU is not a policy violation. A
  paused gate refuses new work and releases everyone already waiting with
  `{:error, :paused}`; a generation already in flight is allowed to finish,
  because killing it would waste the work and leave Ollama holding the model.
  The pause expires on its own so a forgotten lever cannot stop local inference
  forever.

  ## Waiting is per node, not global

  The key is the node's URL — the hardware — so air and mini each get their own
  slot and one node being busy never holds up the other.

  ## Failure modes open, not closed

  A concurrency guard that can wedge the bot would be worse than the pile-up it
  prevents, so: if this process is not running the work runs anyway, and if a
  holder dies without releasing its monitor frees the slot.
  """

  use GenServer
  require Logger

  @config_concurrency "OLLAMA_NODE_MAX_CONCURRENCY"
  @config_waiting "OLLAMA_NODE_MAX_WAITING"
  @config_wait_ms "OLLAMA_NODE_MAX_WAIT_MS"
  @default_concurrency 1
  @default_waiting 2
  @default_wait_ms 600_000
  @long_wait_log_ms 1_000
  @default_pause_ms 900_000
  @min_pause_ms 1_000
  @max_pause_ms 28_800_000
  @max_pause_reason 200
  @max_pause_by 120

  @type key :: String.t()
  @type label :: String.t() | nil

  @doc """
  Starts the gate.

  `:max_concurrency`, `:max_waiting` and `:max_wait_ms` override the env limits;
  `:name` overrides the registered name (tests and, in principle, a second gate
  for a second fleet).
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc """
  Runs `fun` while holding a slot on `key`, releasing it however `fun` ends.

  Returns `fun`'s own result, or the gate's refusal — `{:error, :queue_full}`,
  `{:error, :queue_timeout}`, or `{:error, :paused}` — which is shaped like a
  provider error so a caller (and the provider chain) can treat it as one.
  """
  @spec run(key(), label(), (-> result), keyword()) :: result | {:error, atom()}
        when result: term()
  def run(key, label, fun, opts \\ []) when is_function(fun, 0) do
    case acquire_if_running(key, label, opts) do
      :ok ->
        try do
          fun.()
        after
          release(key)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Takes a slot on `key`, or waits for one, or refuses.

  Always replies — `:ok`, `{:error, :queue_full}`, `{:error, :queue_timeout}`,
  `{:error, :paused}` — so a caller may block on it forever without hanging on
  an answer that will never come.
  """
  @spec acquire(key(), label(), keyword()) :: :ok | {:error, atom()}
  def acquire(key, label \\ nil, opts \\ []) do
    GenServer.call(server(), {:acquire, key_for(key), label, opts[:max_waiting]}, :infinity)
  end

  @doc "Gives back the slot taken by `acquire/2` on `key`."
  @spec release(key()) :: :ok
  def release(key) do
    GenServer.cast(server(), {:release, key_for(key), self()})
  end

  @doc """
  The identity a slot is keyed by.

  Two names for one machine are two names for ONE GPU. A node is configured with
  more than one name (tailnet, LAN, loopback — see `OllamaHealthChecker`) and the
  probe settles on whichever answers, so the URL a call lands on is not a stable
  identity; keying on it would hand out a second slot the moment the probe moved
  to the next name. The node's name is the stable identity. A URL the health
  checker cannot name stays its own key.
  """
  @spec key_for(String.t()) :: key()
  def key_for(url) when is_binary(url) do
    BotArmyLlm.OllamaHealthChecker.owner_of_url(url) || url
  end

  @doc "Which job holds each node, and which jobs wait behind it."
  @spec status() :: %{optional(key()) => map()}
  def status do
    GenServer.call(server(), :status)
  end

  @doc """
  Whether this node has work in it — a generation holding a slot, or a request
  waiting for one.

  This is what keeps a *busy* machine from being reported as a *broken* one. A
  health probe is an ordinary one-token generation: it queues behind the same
  `OLLAMA_NUM_PARALLEL` slots as real turns, so on a loaded node it can time out
  at 15 s without the daemon being wrong in any way (2026-11-30: mini was marked
  unhealthy by its own probe while a turn was running, and every caller got
  `no_providers_available` in 0 ms while holding a ten-minute budget).

  Reads across names: the queue keys slots by the node's name, but a caller may
  ask with the name it has (`:air`) or the string it read from config (`"air"`).
  """
  @spec busy?(term()) :: boolean()
  def busy?(key) do
    case Process.whereis(server()) do
      nil -> false
      _pid -> GenServer.call(server(), {:busy?, key})
    end
  end

  @doc """
  The capacity picture: whether local generation is paused, how many jobs each
  node runs and queues, and the limits that produced those numbers.

  Counts, not job ids — this is read by the War Room, and the room does not need
  to know which prompt is running to say that the machine is saturated.
  """
  @spec capacity_status() :: map()
  def capacity_status do
    case Process.whereis(server()) do
      nil -> unavailable_capacity()
      _pid -> GenServer.call(server(), :capacity_status)
    end
  end

  @doc """
  Pauses local generation for `ttl_ms` (default fifteen minutes, capped at eight
  hours). New work is refused and waiting work is released; in-flight work may
  finish. Calling it again extends the pause.
  """
  @spec pause(binary() | nil, keyword()) :: :ok | {:error, atom()}
  def pause(reason \\ nil, opts \\ []) do
    case Process.whereis(server()) do
      nil -> {:error, :not_running}
      _pid -> GenServer.call(server(), {:pause, reason, opts})
    end
  end

  @doc "Lifts a pause immediately."
  @spec resume() :: :ok | {:error, atom()}
  def resume do
    case Process.whereis(server()) do
      nil -> {:error, :not_running}
      _pid -> GenServer.call(server(), :resume)
    end
  end

  @doc "Whether local generation is paused right now."
  @spec paused?() :: boolean()
  def paused? do
    case Process.whereis(server()) do
      nil -> false
      _pid -> GenServer.call(server(), :paused?)
    end
  end

  @doc """
  The job id of the process doing the asking, when a chat job is the asker.

  Set by `BotArmyLlm.NATS.Consumer` on the process that runs the job, so a wait
  and a refusal can name the job they belong to instead of a bare pid — the
  difference between "mini is busy" and "job 4f2c… is why mini is busy".
  """
  @spec queued_label() :: label()
  def queued_label do
    Process.get(:llm_job_id)
  end

  @impl true
  def init(opts) do
    {:ok,
     %{
       nodes: %{},
       max_concurrency:
         positive(opts[:max_concurrency], config(@config_concurrency, @default_concurrency)),
       max_waiting: non_negative(opts[:max_waiting], config(@config_waiting, @default_waiting)),
       max_wait_ms: positive(opts[:max_wait_ms], config(@config_wait_ms, @default_wait_ms)),
       paused_until: nil,
       paused_reason: nil,
       paused_by: nil,
       pause_token: nil,
       pause_timer: nil
     }}
  end

  @impl true
  def handle_call({:acquire, key, label}, from, state) do
    admit(key, from, label, state.max_waiting, state)
  end

  def handle_call({:acquire, key, label, max_waiting}, from, state) do
    admit(key, from, label, wait_limit(max_waiting, state), state)
  end

  def handle_call(:status, _from, state) do
    {:reply, describe(state), state}
  end

  def handle_call({:busy?, key}, _from, state) do
    {:reply, node_busy?(state, key), state}
  end

  def handle_call(:capacity_status, _from, state) do
    {:reply, capacity_describe(state), state}
  end

  def handle_call(:paused?, _from, state) do
    {:reply, paused_now?(state), state}
  end

  def handle_call({:pause, reason, opts}, _from, state) do
    ttl_ms = pause_ttl(opts)
    token = make_ref()
    timer = Process.send_after(self(), {:pause_expired, token}, ttl_ms)

    if state.pause_timer, do: Process.cancel_timer(state.pause_timer)

    state = refuse_waiters(state, :paused)

    {:reply, :ok,
     %{
       state
       | paused_until: now_ms() + ttl_ms,
         paused_reason: pause_reason(reason),
         paused_by: pause_by(opts),
         pause_token: token,
         pause_timer: timer
     }}
  end

  def handle_call(:resume, _from, state) do
    if state.pause_timer, do: Process.cancel_timer(state.pause_timer)
    {:reply, :ok, clear_pause(state)}
  end

  @impl true
  def handle_cast({:release, key, pid}, state) do
    {:noreply, promote(key, drop_holder(state, key, pid))}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case owner_of(state, ref) do
      nil -> {:noreply, state}
      key -> {:noreply, promote(key, drop_ref(state, key, ref))}
    end
  end

  def handle_info({:wait_timeout, key, ref}, state) do
    {:noreply, expire(key, ref, state)}
  end

  def handle_info({:pause_expired, token}, state) do
    if state.pause_token == token do
      {:noreply, clear_pause(state)}
    else
      {:noreply, state}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  # The bot must keep serving if the guard is missing, so an absent queue means
  # "go ahead" rather than an exception on the generation path.
  defp acquire_if_running(key, label, opts) do
    case Process.whereis(server()) do
      nil -> :ok
      _pid -> acquire(key, label, opts)
    end
  end

  # A caller that polls an async job can afford a deeper line than the env default,
  # never a shallower one.
  defp wait_limit(requested, state) when is_integer(requested) and requested > state.max_waiting,
    do: requested

  defp wait_limit(_requested, state), do: state.max_waiting

  # The gate is a singleton in production and an injectable *name* in tests, the
  # same seam this bot uses for its health checker and rotator.
  defp server do
    Application.get_env(:bot_army_llm, :node_queue_server, __MODULE__)
  end

  defp admit(key, from, label, max_waiting, state) do
    node = node(state, key)
    {pid, _tag} = from

    cond do
      paused_now?(state) ->
        {:reply, {:error, :paused}, state}

      map_size(node.holders) < state.max_concurrency ->
        {:reply, :ok, put_node(state, key, add_holder(node, pid, label))}

      length(node.waiting) < max_waiting ->
        {:noreply, put_node(state, key, enqueue(node, key, from, label, state))}

      true ->
        log_refusal(key, label)
        {:reply, {:error, :queue_full}, state}
    end
  end

  defp enqueue(node, key, from, label, state) do
    {pid, _tag} = from
    ref = Process.monitor(pid)
    timer = Process.send_after(self(), {:wait_timeout, key, ref}, state.max_wait_ms)

    waiter = %{from: from, pid: pid, label: label, ref: ref, timer: timer, at: now_ms()}
    %{node | waiting: node.waiting ++ [waiter]}
  end

  defp expire(key, ref, state) do
    node = node(state, key)

    case Enum.split_with(node.waiting, &(&1.ref == ref)) do
      {[waiter], rest} ->
        GenServer.reply(waiter.from, {:error, :queue_timeout})
        Process.demonitor(waiter.ref, [:flush])

        Logger.warning(
          "LLM node #{key} refused #{label_of(waiter)} after waiting #{waited_ms(waiter)}ms " <>
            "(OLLAMA_NODE_MAX_WAIT_MS)"
        )

        put_node(state, key, %{node | waiting: rest})

      {[], _all} ->
        state
    end
  end

  defp promote(key, state) do
    node = node(state, key)

    if map_size(node.holders) < state.max_concurrency and node.waiting != [] do
      [waiter | rest] = node.waiting
      Process.cancel_timer(waiter.timer)
      GenServer.reply(waiter.from, :ok)
      log_long_wait(key, waiter)

      granted = %{node | waiting: rest}
      put_node(state, key, add_holder(granted, waiter.pid, waiter.label, waiter.ref))
    else
      state
    end
  end

  defp add_holder(node, pid, label, ref \\ nil) do
    ref = ref || Process.monitor(pid)

    %{
      node
      | holders: Map.put(node.holders, ref, %{pid: pid, label: label, at: now_ms(), ref: ref})
    }
  end

  defp drop_holder(state, key, pid) do
    node = node(state, key)

    {dropped, kept} =
      Enum.split_with(node.holders, fn {_ref, holder} -> holder.pid == pid end)

    Enum.each(dropped, fn {ref, _holder} -> Process.demonitor(ref, [:flush]) end)
    put_node(state, key, %{node | holders: Map.new(kept)})
  end

  defp drop_ref(state, key, ref) do
    node = node(state, key)

    case Map.pop(node.holders, ref) do
      {nil, _holders} ->
        put_node(state, key, %{node | waiting: Enum.reject(node.waiting, &(&1.ref == ref))})

      {_holder, holders} ->
        put_node(state, key, %{node | holders: holders})
    end
  end

  defp owner_of(state, ref) do
    Enum.find_value(state.nodes, fn {key, node} ->
      holding = Enum.any?(node.holders, fn {holder_ref, _} -> holder_ref == ref end)
      waiting = Enum.any?(node.waiting, &(&1.ref == ref))

      if holding or waiting, do: key
    end)
  end

  # A slot held or a request queued — the queue's own definition of "the machine
  # is in use", which is the only reason a health probe is allowed to call a
  # timed-out node busy instead of broken. A node this queue has never seen is
  # not busy: silence is not work.
  defp node_busy?(state, key) do
    case Enum.find(Map.keys(state.nodes), &(to_string(&1) == to_string(key))) do
      nil -> false
      found -> Map.get(state.nodes, found) |> entry_busy?()
    end
  end

  defp entry_busy?(node), do: map_size(node.holders) > 0 or node.waiting != []

  defp describe(state) do
    Map.new(state.nodes, fn {key, node} ->
      {key,
       %{
         running: node.holders |> Map.values() |> Enum.map(&label_of/1) |> Enum.sort(),
         waiting: Enum.map(node.waiting, &label_of/1),
         max_concurrency: state.max_concurrency,
         max_waiting: state.max_waiting
       }}
    end)
  end

  defp capacity_describe(state) do
    nodes =
      state.nodes
      |> Enum.map(fn {key, node} -> capacity_node(key, node, state) end)
      |> Enum.sort_by(& &1["node"])

    paused = paused_now?(state)

    %{
      "available" => true,
      "as_of" => BotArmyLibraryRuntime.Timestamp.utc_iso8601(DateTime.utc_now()),
      "paused" => paused,
      "paused_reason" => if(paused, do: state.paused_reason),
      "paused_by" => if(paused, do: state.paused_by),
      "paused_until" => if(paused, do: iso_until(state.paused_until)),
      "nodes" => nodes,
      "totals" => %{
        "nodes" => length(nodes),
        "running" => Enum.sum(Enum.map(nodes, & &1["running"])),
        "waiting" => Enum.sum(Enum.map(nodes, & &1["waiting"])),
        "saturated" => Enum.count(nodes, &(&1["pressure"] == "saturated"))
      },
      "limits" => capacity_limits(state)
    }
  end

  defp capacity_node(key, node, state) do
    running = map_size(node.holders)
    waiting = length(node.waiting)

    pressure =
      cond do
        running == 0 and waiting == 0 -> "idle"
        running >= state.max_concurrency and waiting >= state.max_waiting -> "saturated"
        waiting > 0 -> "queued"
        true -> "busy"
      end

    %{
      "node" => to_string(key),
      "running" => running,
      "waiting" => waiting,
      "max_concurrency" => state.max_concurrency,
      "max_waiting" => state.max_waiting,
      "pressure" => pressure
    }
  end

  defp capacity_limits(state) do
    %{
      "max_concurrency" => state.max_concurrency,
      "max_waiting" => state.max_waiting,
      "max_wait_ms" => state.max_wait_ms,
      "pause_default_ms" => @default_pause_ms,
      "pause_max_ms" => @max_pause_ms
    }
  end

  defp unavailable_capacity do
    %{
      "available" => false,
      "reason" => "node queue is not running",
      "paused" => false,
      "nodes" => [],
      "totals" => %{"nodes" => 0, "running" => 0, "waiting" => 0, "saturated" => 0},
      "limits" => %{
        "max_concurrency" => @default_concurrency,
        "max_waiting" => @default_waiting,
        "max_wait_ms" => @default_wait_ms,
        "pause_default_ms" => @default_pause_ms,
        "pause_max_ms" => @max_pause_ms
      }
    }
  end

  defp refuse_waiters(state, reason) do
    nodes =
      Map.new(state.nodes, fn {key, node} ->
        Enum.each(node.waiting, fn waiter ->
          if waiter.timer, do: Process.cancel_timer(waiter.timer)
          Process.demonitor(waiter.ref, [:flush])
          GenServer.reply(waiter.from, {:error, reason})
        end)

        {key, %{node | waiting: []}}
      end)

    %{state | nodes: nodes}
  end

  defp clear_pause(state) do
    %{
      state
      | paused_until: nil,
        paused_reason: nil,
        paused_by: nil,
        pause_token: nil,
        pause_timer: nil
    }
  end

  defp paused_now?(%{paused_until: nil}), do: false
  defp paused_now?(%{paused_until: until}), do: now_ms() < until

  defp pause_ttl(opts) do
    case Keyword.get(opts, :ttl_ms, @default_pause_ms) do
      int when is_integer(int) -> int |> max(@min_pause_ms) |> min(@max_pause_ms)
      _other -> @default_pause_ms
    end
  end

  defp pause_reason(reason) when is_binary(reason) do
    case String.trim(reason) do
      "" -> "local inference paused by an operator"
      text -> String.slice(text, 0, @max_pause_reason)
    end
  end

  defp pause_reason(_reason), do: "local inference paused by an operator"

  defp pause_by(opts) do
    case Keyword.get(opts, :by) do
      by when is_binary(by) ->
        case String.trim(by) do
          "" -> nil
          text -> String.slice(text, 0, @max_pause_by)
        end

      _by ->
        nil
    end
  end

  defp iso_until(until) do
    DateTime.utc_now()
    |> DateTime.add(until - now_ms(), :millisecond)
    |> BotArmyLibraryRuntime.Timestamp.utc_iso8601()
  end

  defp node(state, key) do
    Map.get_lazy(state.nodes, key, fn -> %{holders: %{}, waiting: []} end)
  end

  defp put_node(state, key, node) do
    %{state | nodes: Map.put(state.nodes, key, node)}
  end

  defp label_of(%{label: nil, pid: pid}), do: "pid:#{inspect(pid)}"
  defp label_of(%{label: label}), do: label

  defp log_long_wait(key, waiter) do
    waited = waited_ms(waiter)

    if waited >= @long_wait_log_ms do
      Logger.info(
        "LLM node #{key} was busy: job #{label_of(waiter)} waited #{waited}ms for its slot"
      )
    end
  end

  defp log_refusal(key, label) do
    Logger.warning(
      "LLM node #{key} is saturated and its wait list is full — refusing job " <>
        "#{label || "pid:#{inspect(self())}"} rather than queueing it without a bound"
    )
  end

  defp waited_ms(%{at: at}) when is_integer(at), do: now_ms() - at
  defp waited_ms(_waiter), do: 0

  defp now_ms, do: System.monotonic_time(:millisecond)

  defp config(name, default) do
    name
    |> BotArmyLibraryRuntime.ConfigLoader.get(to_string(default))
    |> parse_int(default)
  rescue
    _error -> default
  end

  defp parse_int(value, default) do
    case Integer.parse(to_string(value)) do
      {parsed, _rest} -> parsed
      :error -> default
    end
  rescue
    _error -> default
  end

  defp positive(value, default) do
    case value do
      nil -> default
      int when is_integer(int) and int > 0 -> int
      _other -> default
    end
  end

  defp non_negative(value, default) do
    case value do
      nil -> default
      int when is_integer(int) and int >= 0 -> int
      _other -> default
    end
  end
end
