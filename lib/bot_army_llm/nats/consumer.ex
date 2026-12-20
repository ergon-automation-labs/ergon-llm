defmodule BotArmyLlm.NATS.Consumer do
  @moduledoc """
  NATS message consumer for the LLM bot.

  Subscribes to NATS subjects matching LLM message patterns:
  - `llm.prompt.*` - Prompt-related events

  Messages are decoded using BotArmyLibraryCore.NATS.Decoder and routed to
  appropriate handlers based on the event type.

  ## Features

  - Automatic subscription to LLM topics
  - Message decoding and validation
  - Event-based routing to handlers
  - Graceful error handling and recovery
  - Comprehensive logging

  ## Connection Management

  The consumer maintains a persistent NATS connection. If the connection
  is lost, it will attempt to reconnect with exponential backoff.
  """

  use GenServer
  require Logger

  alias BotArmyLibraryCore.NATS.Decoder
  alias BotArmyLlm.EmbeddingWorkerPool
  alias BotArmyLlm.ExecutionLane
  alias BotArmyLlm.JobBell
  alias BotArmyLlm.JobStore
  alias BotArmyLlm.LlmClient
  alias BotArmyLlm.ModelType
  alias BotArmyLlm.NodeQueue
  alias BotArmyLibraryRuntime.Registry

  alias BotArmyLlm.Handlers.{
    ClaudeCodeHandler,
    ConversationHandler,
    InferenceHandler,
    NarrativeHandler,
    PromptHandler,
    RAGHandler,
    ResponseHandler,
    SkillExecuteHandler,
    SubtaskHandler,
    VisionHandler
  }

  alias BotArmyLibraryRuntime.Intent.ArmyOpinionVote
  alias BotArmyLibraryRuntime.NATS.Connection

  @reconnect_delay_ms 5000
  @registry_heartbeat_ms 20_000
  @pi_go_llm_lane_subjects [
    "pi-go.llm.request.chat.urgent",
    "pi-go.llm.request.chat.interactive",
    "pi-go.llm.request.chat.background"
  ]

  @subjects [
    %{subject: "llm.request.chat", type: :request_reply, description: "Chat request/reply"},
    %{
      subject: "pi-go.llm.request.chat",
      type: :request_reply,
      description: "Pi-go dedicated chat request/reply"
    },
    %{
      subject: "pi-go.llm.request.chat.urgent",
      type: :request_reply,
      description: "Pi-go urgent lane chat request/reply"
    },
    %{
      subject: "pi-go.llm.request.chat.interactive",
      type: :request_reply,
      description: "Pi-go interactive lane chat request/reply"
    },
    %{
      subject: "pi-go.llm.request.chat.background",
      type: :request_reply,
      description: "Pi-go background lane chat request/reply"
    },
    %{subject: "llm.prompt.submit", type: :request_reply, description: "Submit prompt"},
    %{
      subject: "llm.skill.prompt.submit",
      type: :request_reply,
      description: "Dedicated prompt submit for skills execution"
    },
    %{subject: "llm.inference.chain", type: :subscribe, description: "Execute chain"},
    %{subject: "llm.inference.converse", type: :subscribe, description: "Converse"},
    %{subject: "llm.response.parse", type: :subscribe, description: "Parse response"},
    %{subject: "llm.vision.analyze", type: :subscribe, description: "Analyze image"},
    %{subject: "llm.embed.request", type: :subscribe, description: "Generate embedding"},
    %{
      subject: "llm.embed.request.bulk",
      type: :subscribe,
      description: "Generate embedding (bulk/background traffic)"
    },
    %{subject: "llm.rag.index", type: :subscribe, description: "Index document"},
    %{subject: "llm.rag.search", type: :subscribe, description: "Search documents"},
    %{subject: "llm.rag.delete", type: :subscribe, description: "Delete document"},
    %{
      subject: "llm.claude_code.complete",
      type: :request_reply,
      description: "Claude Code completion"
    },
    %{
      subject: "llm.skill.execute",
      type: :request_reply,
      description: "Execute skill through skills bot",
      capabilities: ["skills.execute"]
    },
    %{subject: "llm.usage.query", type: :request_reply, description: "Query token usage"},
    %{subject: "llm.metrics.get", type: :request_reply, description: "Get metrics"},
    %{
      subject: "llm.contribution.get",
      type: :request_reply,
      description:
        "Work each host served (embed/rerank: requests, items, tokens, busy_ms) over the last N days"
    },
    %{subject: "llm.queue.status", type: :request_reply, description: "Get queue status"},
    %{
      subject: "llm.capacity.status",
      type: :request_reply,
      description: "Local inference capacity: pause state, per-node load, and limits"
    },
    %{
      subject: "llm.capacity.pause",
      type: :request_reply,
      description: "Pause local inference for a bounded time (separate from army-halt)"
    },
    %{
      subject: "llm.capacity.resume",
      type: :request_reply,
      description: "Resume local inference immediately"
    },
    %{
      subject: "events.llm.completion",
      type: :publish,
      description: "LLM completion event"
    },
    %{
      subject: "events.llm.response.parsed",
      type: :publish,
      description: "LLM response parsed event"
    },
    %{
      subject: "events.llm.error",
      type: :publish,
      description: "LLM error event"
    },
    %{
      subject: "llm.node.reserve",
      type: :request_reply,
      description:
        "Hold a node's GPU for one model (node, model, ttl, reason) so it is not evicted; " <>
          "routing skips a reserved node and an oversized model is refused for it"
    },
    %{
      subject: "llm.node.release",
      type: :request_reply,
      description: "Lift a node reservation immediately"
    },
    %{
      subject: "llm.node.status",
      type: :request_reply,
      description: "Node reservations, eviction events, and which nodes answer and are held"
    },
    %{
      subject: "llm.job.status",
      type: :request_reply,
      description: "Poll a backgrounded (async) chat job by job_id"
    },
    %{
      subject: "llm.job.cancel",
      type: :request_reply,
      description: "Cancel a queued async job by job_id (a job already running cannot be stopped)"
    },
    %{
      subject: "llm.triage.status",
      type: :request_reply,
      description: "Triage queue: mode (cloud|triage), depth by lane, oldest wait, in flight"
    },
    %{
      subject: "llm.triage.mode",
      type: :request_reply,
      description:
        "Pin the triage queue to cloud or triage, or give it back to the breakers (mode: cloud|triage|auto). No mode reads"
    },
    %{
      subject: "llm.decide",
      type: :request_reply,
      description:
        "Fast decisions via Clef: state + typed questions (choice|noul|score) -> scored answers; where local|large|cloud"
    },
    # Cross-bot conversation protocol
    %{
      subject: "conv.request.llm.*",
      type: :subscribe,
      description: "Cross-bot conversation requests",
      capabilities: ["llm.summarize", "llm.classify", "llm.ask"],
      conversation_support: %{supported: true, message_types: ["query", "gossip"], max_turns: 2}
    },
    %{
      subject: "conv.mailbox.llm",
      type: :subscribe,
      description: "Cross-bot mailbox messages",
      capabilities: ["gossip.check_in"]
    },
    %{
      subject: "conv.followup.*",
      type: :subscribe,
      description: "Multi-turn conversation followups"
    },
    %{
      subject: "gossip.poll.broadcast",
      type: :subscribe,
      description: "Army general poll broadcasts"
    },
    %{
      subject: "llm.army.opinion.vote",
      type: :request_reply,
      description: "Army opinion collect voter (persona-style choice)"
    },
    %{
      subject: "dispatcher.subtask.intent.bot_army_llm",
      type: :subscribe,
      description: "Dispatcher subtask intent (Phase 2: autonomous execution)"
    },
    %{
      subject: "bridge.narrative.refresh",
      type: :request_reply,
      description: "Nova narrative generation request"
    }
  ]

  # API

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  # Callbacks

  @impl true
  def init(opts) do
    Logger.info("Starting LLM NATS consumer")

    state = %{
      subscriptions: [],
      reconnect_attempt: 0,
      opts: opts,
      connection: nil,
      # LeaderElection announces the real role shortly after startup; defaulting
      # to standby means a not-yet-elected node never answers business traffic.
      role: :standby
    }

    {:ok, state, {:continue, :connect}}
  end

  @impl true
  def handle_continue(:connect, state) do
    case GenServer.call(Connection, :get_connection, 5000) do
      {:ok, conn} ->
        Connection.subscribe_to_status()
        state = %{state | connection: conn}

        if state.role == :primary do
          subscribe_to_topics(conn, state)
        else
          Logger.info("LLM consumer standby — not subscribing to business subjects")
          {:noreply, register_with_role(%{state | subscriptions: []})}
        end

      {:error, _reason} ->
        handle_connection_unavailable(state)
    end
  end

  @doc """
  Called by `BotArmyLibraryRuntime.LeaderElection`'s `on_role_change` callback.
  """
  def leader_role_changed(role) when role in [:primary, :standby] do
    GenServer.cast(__MODULE__, {:leader_role_changed, role})
  end

  @impl true
  def handle_cast({:leader_role_changed, :primary}, %{connection: nil} = state) do
    Logger.warning(
      "LLM consumer designated PRIMARY, but NATS not connected yet — will subscribe once connected"
    )

    {:noreply, %{state | role: :primary}}
  end

  def handle_cast({:leader_role_changed, :primary}, %{subscriptions: []} = state) do
    Logger.warning("LLM consumer becoming PRIMARY — subscribing to business subjects")
    subscribe_to_topics(state.connection, %{state | role: :primary})
  end

  def handle_cast({:leader_role_changed, :primary}, state) do
    {:noreply, %{state | role: :primary}}
  end

  def handle_cast({:leader_role_changed, :standby}, state) do
    Logger.warning("LLM consumer becoming STANDBY — unsubscribing from business subjects")

    if state.connection do
      Enum.each(state.subscriptions, &Gnat.unsub(state.connection, &1))
    end

    {:noreply, register_with_role(%{state | role: :standby, subscriptions: []})}
  end

  # The subjects this consumer actually subscribes to. It is deliberately its own
  # list, separate from `@subjects` (what the fleet registry is told this bot can
  # answer): the registry entry is also read by other bots to discover peers.
  #
  # Keeping them separate means they can drift — and they did: `llm.job.status`
  # was advertised but never subscribed, so a caller that polled a backgrounded
  # job (the wife care narrator, 0.1.27) would wait forever on a responder that
  # was not there. `subscription_subjects/0` and `advertised_subjects/0` are public
  # so a test can assert every advertised subject is actually subscribed.
  @business_subjects [
    "llm.request.chat",
    "pi-go.llm.request.chat",
    "pi-go.llm.request.chat.urgent",
    "pi-go.llm.request.chat.interactive",
    "pi-go.llm.request.chat.background",
    "llm.prompt.submit",
    "llm.skill.prompt.submit",
    "llm.inference.chain",
    "llm.inference.converse",
    "llm.response.parse",
    "llm.vision.analyze",
    "llm.embed.request",
    "llm.embed.request.bulk",
    "llm.rag.index",
    "llm.rag.search",
    "llm.rag.delete",
    "llm.claude_code.complete",
    "llm.skill.execute",
    "llm.usage.query",
    "llm.metrics.get",
    "llm.contribution.get",
    "llm.queue.status",
    "llm.capacity.status",
    "llm.capacity.pause",
    "llm.capacity.resume",
    "llm.node.reserve",
    "llm.node.release",
    "llm.node.status",
    "llm.job.status",
    "llm.job.cancel",
    "llm.triage.status",
    "llm.triage.mode",
    "llm.decide",
    "conv.request.llm.>",
    "conv.mailbox.llm",
    "conv.followup.>",
    "gossip.poll.broadcast",
    "llm.army.opinion.vote",
    "bridge.narrative.refresh",
    "events.llm.completion",
    "events.llm.response.parsed",
    "events.llm.error",
    # Advertised and handled since Phase 2, but never actually subscribed — the
    # dispatcher's LLM subtasks went nowhere. Inert while no dispatcher runs.
    "dispatcher.subtask.intent.bot_army_llm"
  ]

  @doc "The subjects this consumer subscribes to on the broker."
  @spec subscription_subjects() :: [String.t()]
  def subscription_subjects, do: @business_subjects

  # Subjects whose handler changes something shared — a GTD task, a RAG index, a
  # skill's side effect, a dispatcher subtask. A plain subscription means *every*
  # llm_proxy instance does the work: measured 2026-12-14, one publish to
  # `llm.response.parse` produced two `events.llm.response.parsed` frames, one
  # from `llm_proxy@abby-air` and one from `llm_proxy@the-chosen-legend`, and GTD
  # turned one inbox item into two tasks. LeaderElection does not prevent this
  # when each node's lease store is its own: both win and both subscribe as
  # primary. A NATS queue group makes the fleet share the subject instead of
  # multiplying it.
  #
  # Request/reply services are deliberately left unqueued: a caller keeps the
  # first reply and discards the second, and queueing them would route work to
  # whichever instance is connected rather than the one holding the model.
  @queued_subjects [
    "llm.response.parse",
    "llm.rag.index",
    "llm.skill.execute",
    "dispatcher.subtask.intent.bot_army_llm"
  ]
  @queue_group "llm_workers"

  @doc "The queue group a subject is shared through, or `nil` for a plain subscription."
  @spec queue_group_for(String.t()) :: String.t() | nil
  def queue_group_for(subject) when is_binary(subject) do
    if subject in @queued_subjects, do: @queue_group, else: nil
  end

  @doc "The subjects this consumer shares through a queue group."
  @spec queued_subjects() :: [String.t()]
  def queued_subjects, do: @queued_subjects

  @doc "The subjects this bot advertises to the fleet registry."
  @spec advertised_subjects() :: [String.t()]
  def advertised_subjects, do: Enum.map(@subjects, & &1[:subject])

  defp subscribe_to_topics(conn, state) do
    Logger.info("Connected to NATS, subscribing to LLM topics")

    subjects = @business_subjects

    subs =
      Enum.reduce_while(subjects, [], fn subject, acc ->
        result =
          case queue_group_for(subject) do
            nil -> Gnat.sub(conn, self(), subject)
            group -> Gnat.sub(conn, self(), subject, queue_group: group)
          end

        case result do
          {:ok, sub} ->
            Logger.info("LLM consumer subscribed to #{subject}#{queue_note(subject)}")
            {:cont, [sub | acc]}

          {:error, reason} ->
            Logger.error("Failed to subscribe to #{subject}: #{inspect(reason)}")
            {:halt, acc}
        end
      end)

    case subs do
      subs when subs != [] and length(subs) == length(subjects) ->
        {:noreply, register_with_role(%{state | subscriptions: subs})}

      _ ->
        Logger.error("Failed to subscribe to all LLM topics")
        Process.send_after(self(), :reconnect, @reconnect_delay_ms)
        {:noreply, state}
    end
  end

  defp queue_note(subject) do
    case queue_group_for(subject) do
      nil -> ""
      group -> " (queue group #{group}: one instance answers)"
    end
  end

  # Registers with the fleet Registry, reflecting the current role in
  # deployment_status so a standby node is visible but clearly not serving.
  defp register_with_role(state) do
    deployment_status =
      if state.role == :primary do
        Application.get_env(:bot_army_llm, :deployment_status, "deployed")
      else
        "standby"
      end

    BotArmyLibraryRuntime.Registry.register(
      "llm",
      @subjects,
      to_string(Application.spec(:bot_army_llm, :vsn)),
      deployment_status
    )

    Process.send_after(self(), :registry_heartbeat, @registry_heartbeat_ms)
    state
  end

  defp handle_connection_unavailable(state) do
    Logger.warning("NATS connection not ready, will retry")
    Process.send_after(self(), :connect_retry, @reconnect_delay_ms)
    {:noreply, state}
  end

  @impl true
  def handle_info(:connect_retry, state) do
    {:noreply, state, {:continue, :connect}}
  end

  @impl true
  def handle_info({:msg, msg}, state) do
    BotArmyLibraryRuntime.Tracing.with_consumer_span(msg.topic, Map.get(msg, :headers, []), fn ->
      Logger.debug(
        "Received NATS message on subject: #{msg.topic}, has_reply_to: #{msg.reply_to != nil}"
      )

      process_message(msg)
    end)

    {:noreply, state}
  end

  @impl true
  def handle_info(:reconnect, state) do
    Logger.info("Attempting to reconnect to NATS")
    {:noreply, state, {:continue, :connect}}
  end

  @impl true
  def handle_info({:nats, :disconnected}, state) do
    Logger.warning("Disconnected from NATS, will reconnect")
    Process.send_after(self(), :reconnect, @reconnect_delay_ms)
    {:noreply, %{state | subscriptions: [], connection: nil}}
  end

  @impl true
  def handle_info({:nats, :connected}, state) do
    Logger.info("Reconnected to NATS, re-subscribing")
    {:noreply, state, {:continue, :connect}}
  end

  @impl true
  def handle_info(:registry_heartbeat, state) do
    if state.role == :primary, do: BotArmyLlm.GossipPollVoter.maybe_vote_on_heartbeat()
    {:noreply, register_with_role(state)}
  end

  defp process_message(%{topic: "gossip.poll.broadcast", body: body}) do
    case Jason.decode(body) do
      {:ok, decoded} -> BotArmyLlm.GossipPollVoter.handle_poll_broadcast(decoded)
      {:error, reason} -> Logger.warning("Failed to decode gossip poll: #{inspect(reason)}")
    end
  end

  defp process_message(%{reply_to: reply_to, topic: topic, body: body} = msg)
       when not is_nil(reply_to) do
    Logger.debug("Processing request/reply on #{topic}, reply_to: #{reply_to}")

    headers = Map.get(msg, :headers, [])
    decoded = decode_message_fallback(body, topic, reply_to, headers)
    sender = sender_from_headers(headers)

    spawn(fn ->
      # Handed to caller_label/2 in this request's own process; the work then fans out.
      Process.put(:llm_sender, sender)
      handle_request_reply(topic, decoded, reply_to)
    end)
  end

  defp process_message(%{body: body, topic: topic}) do
    case Decoder.decode(body) do
      {:ok, decoded_message} ->
        route_message(decoded_message)

      {:error, reason} ->
        Logger.warning("Failed to decode message from #{topic}: #{inspect(reason)}")
    end
  end

  defp decode_message_fallback(body, topic, reply_to, headers) do
    case Decoder.decode(body) do
      {:ok, decoded_message} ->
        decoded_message

      {:error, _reason} ->
        plain =
          case Jason.decode(body) do
            {:ok, plain} -> plain
            _ -> %{}
          end

        trace_bare_request(topic, reply_to, plain, headers, byte_size(body))
        plain
    end
  end

  # A request without an envelope is served (the decoder's warning is for a message nobody
  # will answer), but NATS carries no sender identity, so the warning alone cannot say who
  # sent it. This line is that evidence: subject, the caller's own `source`/`model`/`lane`
  # fields, which keys it sent, header names, size, and the reply-inbox prefix. Values of
  # anything else are never logged. One line per subject+source per minute, with a count.
  @bare_trace_ms 60_000
  @trace_fields ~w(source model model_type lane async)

  @doc false
  def trace_bare_request(topic, reply_to, decoded, headers, size, now_ms \\ nil) do
    now = now_ms || System.monotonic_time(:millisecond)
    fields = bare_trace_fields(decoded)
    sender = sender_from_headers(headers).bot
    key = {:bare_request_trace, topic, sender, fields["source"]}
    {last, count} = Process.get(key, {nil, 0})

    if last == nil or now - last >= @bare_trace_ms do
      Process.put(key, {now, 0})

      Logger.info(
        "[BareRequest] #{bare_trace_line(topic, reply_to, decoded, headers, size, fields)} " <>
          "(+#{count} since last line)"
      )
    else
      Process.put(key, {last, count + 1})
    end

    :ok
  end

  # The sender a bot's runtime stamped on its message: `x-source-bot` / `x-source-node`. Read here
  # rather than through the runtime so this bot does not depend on which runtime release it was
  # built against; an unstamped message simply has no sender.
  @doc false
  def sender_from_headers(headers) do
    pairs = if is_list(headers), do: headers, else: []

    find = fn name ->
      Enum.find_value(pairs, fn
        {^name, value} when is_binary(value) and value != "" -> value
        _ -> nil
      end)
    end

    %{bot: find.("x-source-bot"), node: find.("x-source-node")}
  end

  @doc false
  def bare_trace_line(topic, reply_to, decoded, headers, size, fields \\ nil) do
    fields = fields || bare_trace_fields(decoded)

    keys =
      if is_map(decoded), do: decoded |> Map.keys() |> Enum.sort() |> Enum.join(","), else: "-"

    header_names =
      headers
      |> List.wrap()
      |> Enum.map(fn
        {name, _value} -> to_string(name)
        other -> inspect(other)
      end)
      |> Enum.sort()
      |> Enum.join(",")

    inbox = reply_to |> to_string() |> String.slice(0, 14)
    shown = Enum.map_join(fields, " ", fn {k, v} -> "#{k}=#{v}" end)

    from =
      case sender_from_headers(headers) do
        %{bot: bot} = sender when is_binary(bot) -> "#{bot}@#{label_part(sender.node)}"
        _ -> "unstamped"
      end

    "topic=#{topic} from=#{from} #{shown} keys=[#{keys}] headers=[#{header_names}] bytes=#{size} reply_inbox=#{inbox}"
  end

  defp bare_trace_fields(decoded) when is_map(decoded) do
    for field <- @trace_fields,
        value = Map.get(decoded, field),
        is_binary(value) or is_boolean(value) or is_number(value),
        into: %{} do
      {field, value |> to_string() |> String.slice(0, 80)}
    end
  end

  defp bare_trace_fields(_decoded), do: %{}

  # Private functions

  defp handle_request_reply("llm.claude_code.complete", message, reply_to),
    do: ClaudeCodeHandler.handle_complete(message, reply_to)

  defp handle_request_reply("llm.skill.execute", message, reply_to),
    do: SkillExecuteHandler.handle_execute(message, reply_to)

  defp handle_request_reply("llm.prompt.submit", message, reply_to),
    do: handle_prompt_request_reply(message, reply_to, false)

  defp handle_request_reply("llm.skill.prompt.submit", message, reply_to),
    do: handle_prompt_request_reply(message, reply_to, true)

  defp handle_request_reply(subject, message, reply_to)
       when subject in ["llm.request.chat", "pi-go.llm.request.chat"] or
              subject in @pi_go_llm_lane_subjects,
       do: handle_chat_request_reply(subject, message, reply_to)

  defp handle_request_reply("llm.usage.query", message, reply_to),
    do: handle_usage_query(message, reply_to)

  defp handle_request_reply("llm.metrics.get", message, reply_to),
    do: handle_metrics_get(message, reply_to)

  defp handle_request_reply("llm.queue.status", message, reply_to),
    do: handle_queue_status(message, reply_to)

  defp handle_request_reply("llm.contribution.get", message, reply_to),
    do: handle_contribution_get(message, reply_to)

  defp handle_request_reply("llm.capacity.status", message, reply_to),
    do: handle_capacity_status(message, reply_to)

  defp handle_request_reply("llm.capacity.pause", message, reply_to),
    do: handle_capacity_pause(message, reply_to)

  defp handle_request_reply("llm.capacity.resume", message, reply_to),
    do: handle_capacity_resume(message, reply_to)

  defp handle_request_reply("llm.node.reserve", message, reply_to),
    do: handle_node_reserve(message, reply_to)

  defp handle_request_reply("llm.node.release", message, reply_to),
    do: handle_node_release(message, reply_to)

  defp handle_request_reply("llm.node.status", message, reply_to),
    do: handle_node_status(message, reply_to)

  defp handle_request_reply("llm.job.status", message, reply_to) do
    case job_status_response(message) do
      :ignore -> :ok
      body -> publish_reply(reply_to, body)
    end
  end

  defp handle_request_reply("llm.job.cancel", message, reply_to) do
    case job_cancel_response(message) do
      :ignore -> :ok
      body -> publish_reply(reply_to, body)
    end
  end

  # A decision can take a model load, so it answers off the consumer's process.
  defp handle_request_reply("llm.decide", message, reply_to) do
    spawn(fn -> publish_reply(reply_to, decide_response(message)) end)
  end

  defp handle_request_reply("llm.triage.status", message, reply_to) do
    publish_reply(reply_to, triage_status_response(message))
  end

  defp handle_request_reply("llm.triage.mode", message, reply_to) do
    publish_reply(reply_to, triage_mode_response(message))
  end

  defp handle_request_reply("llm.army.opinion.vote", message, reply_to) do
    vote = ArmyOpinionVote.build_reply(:llm, message)
    publish_reply(reply_to, vote)
  end

  defp handle_request_reply("bridge.narrative.refresh", message, reply_to),
    do: NarrativeHandler.handle_narrative_request(message, reply_to)

  defp handle_request_reply(subject, _message, _reply_to) do
    Logger.debug("Unknown request/reply subject: #{subject}")
  end

  defp handle_usage_query(message, reply_to) do
    payload = message["payload"] || %{}

    case BotArmyLlm.TokenAccounting.query(build_query_opts(payload)) do
      {:ok, summary} ->
        response = %{
          "event" => "llm.usage.summary",
          "event_id" => message["event_id"],
          "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601(),
          "source" => "bot_army_llm",
          "source_node" => node() |> Atom.to_string(),
          "schema_version" => "1.0",
          "payload" => summary
        }

        publish_reply(reply_to, response)

      {:error, reason} ->
        Logger.error("Usage query failed: #{inspect(reason)}")

        error_response = %{
          "event" => "llm.error",
          "event_id" => message["event_id"],
          "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601(),
          "source" => "bot_army_llm",
          "source_node" => node() |> Atom.to_string(),
          "schema_version" => "1.0",
          "payload" => %{"error" => "Query failed", "reason" => inspect(reason)}
        }

        publish_reply(reply_to, error_response)
    end
  end

  defp handle_metrics_get(message, reply_to) do
    case BotArmyLlm.Metrics.get_summary() do
      summary when is_map(summary) ->
        response = %{
          "event" => "llm.metrics.summary",
          "event_id" => message["event_id"],
          "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601(),
          "source" => "bot_army_llm",
          "source_node" => node() |> Atom.to_string(),
          "schema_version" => "1.0",
          "payload" => summary
        }

        publish_reply(reply_to, response)

      {:error, reason} ->
        Logger.error("Metrics query failed: #{inspect(reason)}")

        error_response = %{
          "event" => "llm.error",
          "event_id" => message["event_id"],
          "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601(),
          "source" => "bot_army_llm",
          "source_node" => node() |> Atom.to_string(),
          "schema_version" => "1.0",
          "payload" => %{"error" => "Metrics query failed", "reason" => inspect(reason)}
        }

        publish_reply(reply_to, error_response)
    end
  end

  @lanes ["urgent", "interactive", "background"]
  @senders ["user", "system", "automated"]

  defp handle_prompt_request_reply(message, reply_to, allow_cloud_when_sensitive) do
    llm_client = Application.get_env(:bot_army_llm, :llm_client, BotArmyLlm.LlmClient)

    run_prompt_door(message, allow_cloud_when_sensitive, llm_client, &publish_reply(reply_to, &1))
  end

  @doc """
  Answers a `llm.prompt.submit`. The caller is stamped *here*, before any work leaves the request's
  process: the sender rides in the request process's dictionary, and a spawned process does not
  inherit it - stamped after, every prompt would arrive unattributed and no route would match.

  With triage on, the prompt is admitted to the queue like a chat request: in the lane its route
  (or its own `priority`) names, ranked by sender, and dropped with `expired_in_queue` if it waits
  past what its caller can. With triage off it runs at once, as it always did.

  A proxy that cannot serve the prompt here answers nothing, for the same reason the chat door
  stays silent: one subscriber per node and no queue group, so silence is what lets the node that
  *can* serve speak. This door had no such check, and on 2026-12-20 a dream's prompt
  (`source: local_ollama`, model pinned to node `mini`) was answered by mini's proxy
  `:no_providers_available` while air was completing the same shape. `serve?: false` opts out for
  a caller that has already asked, or a single-node deployment with no peer to defer to.
  """
  @spec run_prompt_door(map(), boolean(), module(), (map() -> term()), keyword()) ::
          :ok | :deferred | pid()
  def run_prompt_door(message, allow_cloud_when_sensitive, llm_client, publish, opts \\ []) do
    payload = prompt_payload(message)
    compute = fn -> prompt_response(payload, message, allow_cloud_when_sensitive, llm_client) end

    cond do
      not Keyword.get(opts, :serve?, true) ->
        run_admitted(payload, compute, publish, opts)

      serve_prompt_here?(payload, message, allow_cloud_when_sensitive) ->
        run_admitted(payload, compute, publish, opts)

      true ->
        :deferred
    end
  end

  # The gate for `llm.prompt.submit`, asking the same question the turn will ask: the options
  # `prompt_response/4` builds, handed to the same reachability check the chat door uses.
  @doc false
  @spec serve_prompt_here?(map(), map(), boolean()) :: boolean()
  def serve_prompt_here?(payload, _message, allow_cloud_when_sensitive) do
    text = Map.get(payload, "text") || ""

    opts =
      prompt_opts(
        payload,
        Map.get(payload, "model", "auto"),
        Map.get(payload, "allow_cloud_when_sensitive", allow_cloud_when_sensitive),
        Map.get(payload, "reasoning_mode")
      )

    if BotArmyLlm.LlmClient.reachable?(text, opts) do
      true
    else
      Logger.warning(
        "llm_proxy #{node()}: no provider can serve llm.prompt.submit here — staying silent " <>
          "so that the node that can serve is the one that answers"
      )

      record_declined(payload, "llm.prompt.submit")
      false
    end
  end

  defp run_admitted(payload, compute, publish, opts) do
    if Keyword.get(opts, :triage?, BotArmyLlm.TriageAdmission.enabled?()) do
      lane = prompt_lane(payload)

      BotArmyLlm.TriageAdmission.admit(payload, lane,
        reply: publish,
        compute: compute,
        server: Keyword.get(opts, :server, BotArmyLlm.TriageQueue),
        expire_after_ms: BotArmyLlm.TriageAdmission.expire_after_ms(payload)
      )
    else
      spawn(fn -> publish.(compute.()) end)
    end
  end

  defp prompt_lane(payload) do
    case Map.get(payload, "priority") do
      lane when lane in @lanes -> lane
      _ -> "interactive"
    end
  end

  @doc """
  The answer to a `llm.prompt.submit`: `completion` and the model that wrote it, or an `error`.
  `llm_client` is injectable so what the door asks of it is assertable without a model.
  """
  @spec prompt_response(map(), map(), boolean(), module()) :: map()
  def prompt_response(payload, message, allow_cloud_when_sensitive, llm_client) do
    text = payload["text"]
    model = Map.get(payload, "model", "auto")
    prompt_id = Map.get(payload, "prompt_id", UUID.uuid4())
    reasoning_mode = Map.get(payload, "reasoning_mode")
    allow_cloud = Map.get(payload, "allow_cloud_when_sensitive", allow_cloud_when_sensitive)

    Logger.warning(
      "[PromptHandler] Received message=#{inspect(message)}, payload=#{inspect(payload)}, text_len=#{byte_size(text || "")}"
    )

    result =
      try do
        BotArmyLlm.LocalQueueManager.increment()

        if is_nil(text) or text == "" do
          {:error, :empty_prompt}
        else
          llm_client.complete(
            text,
            prompt_opts(payload, model, allow_cloud, reasoning_mode)
          )
        end
      after
        BotArmyLlm.LocalQueueManager.decrement()
      end

    case result do
      {:ok, resp} ->
        # Record tokens and cost for metrics
        if Process.whereis(BotArmyLlm.Metrics) do
          tokens_in = Map.get(resp, :tokens_input, 0)
          tokens_out = Map.get(resp, :tokens_output, 0)
          # Cost calculation would go here if we had pricing data in this process
          BotArmyLlm.Metrics.record_tokens_and_cost(
            Atom.to_string(resp.provider),
            resp.model_used,
            tokens_in,
            tokens_out,
            nil
          )
        end

        %{
          "completion" => resp.completion,
          "model" => resp.model_used,
          "tokens" => %{
            "input" => Map.get(resp, :tokens_input, 0),
            "output" => Map.get(resp, :tokens_output, 0)
          },
          "prompt_id" => prompt_id
        }

      {:error, reason} ->
        %{"error" => inspect(reason), "prompt_id" => prompt_id}
    end
  end

  defp handle_queue_status(message, reply_to) do
    Logger.debug("handle_queue_status called, reply_to: #{reply_to}")
    queue_status = BotArmyLlm.LocalQueueManager.queue_status()
    Logger.debug("Queue status: #{inspect(queue_status)}")

    response = %{
      "event" => "llm.queue.status.response",
      "event_id" => message["event_id"],
      "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "source" => "bot_army_llm",
      "source_node" => node() |> Atom.to_string(),
      "schema_version" => "1.0",
      "payload" => queue_status
    }

    Logger.debug("Publishing queue status response")
    publish_reply(reply_to, response)
  end

  @doc """
  The `llm.decide` answer: Clef's scored answers with `"ok": true`, or `"ok": false` and an
  `error` with a `code` (`invalid_request`, `model_not_configured`, `circuit_open`, `clef_http`,
  `unreachable`, `bad_answer`, `crashed`) that never carries the request's state.

  Reads the caller's fields from `"payload"` when the request arrives in an envelope.
  `decide` is injectable so each answer is assertable without a model.
  """
  @spec decide_response(map(), (map() -> {:ok, map()} | {:error, term()})) :: map()
  def decide_response(message, decide \\ &BotArmyLlm.Clef.decide/1) do
    request =
      case message do
        %{"payload" => %{} = inner} -> inner
        other -> other
      end

    payload =
      if BotArmyLlm.Sealed.sealed?(request),
        do: sealed_decide(request, decide),
        else: plain_decide(request, decide)

    capacity_response("llm.decide.response", payload, message)
  end

  defp plain_decide(request, decide) do
    case decide.(request) do
      {:ok, reply} -> Map.put(reply, "ok", true)
      {:error, reason} -> %{"ok" => false, "error" => decide_error(reason)}
    end
  rescue
    e ->
      %{
        "ok" => false,
        "error" => %{
          "code" => "crashed",
          "detail" => Exception.message(e) |> String.slice(0, 200)
        }
      }
  end

  # A sealed decision: state and questions arrive sealed, the answers leave sealed, and it
  # never runs where=cloud (that would send the state to ollama.com). Errors carry codes only.
  defp sealed_decide(%{"sealed" => env} = request, decide) do
    rid = request["request_id"]

    with true <- (is_binary(rid) and rid != "") || {:error, :sealed_needs_request_id},
         {:ok, inner} <- BotArmyLlm.Sealed.open(env, BotArmyLlm.Sealed.aad(:request, rid)),
         opened = request |> Map.delete("sealed") |> Map.merge(inner),
         true <- opened["where"] != "cloud" || {:error, :sealed_requires_local},
         {:ok, reply} <- safe_decide(decide, opened),
         {:ok, sealed} <-
           BotArmyLlm.Sealed.seal(
             Map.take(reply, ["answers"]),
             env["kid"],
             BotArmyLlm.Sealed.aad(:response, rid)
           ) do
      reply
      |> Map.drop(["answers"])
      |> Map.merge(%{"ok" => true, "request_id" => rid, "sealed" => sealed})
    else
      {:error, reason} ->
        %{"ok" => false, "request_id" => rid, "error" => %{"code" => sealed_error_code(reason)}}
    end
  end

  defp safe_decide(decide, request) do
    decide.(request)
  rescue
    _ -> {:error, :crashed}
  end

  defp decide_error({:invalid_request, msg}), do: %{"code" => "invalid_request", "detail" => msg}

  defp decide_error({:model_not_configured, {:clef, where}}),
    do: %{
      "code" => "model_not_configured",
      "detail" => "no Clef model configured for where=#{where}"
    }

  defp decide_error({:unknown_node, node}),
    do: %{"code" => "unknown_node", "detail" => "no URL for node #{node}"}

  defp decide_error({:circuit_open, breaker, retry_after_ms}),
    do: %{
      "code" => "circuit_open",
      "detail" => "#{breaker} breaker open",
      "retry_after_ms" => retry_after_ms
    }

  defp decide_error({:clef_http, status, detail}),
    do: %{"code" => "clef_http", "status" => status, "detail" => detail}

  defp decide_error({:clef_unreachable, reason}),
    do: %{"code" => "unreachable", "detail" => inspect(reason)}

  defp decide_error(:clef_bad_answer),
    do: %{"code" => "bad_answer", "detail" => "Clef's reply had no answers"}

  defp decide_error(other),
    do: %{"code" => "error", "detail" => inspect(other) |> String.slice(0, 200)}

  @doc """
  The `llm.triage.status` answer: whether triage is on, whether its queue is running,
  and the queue's own summary (mode, depth by lane, oldest wait, in flight, totals).

  Triage that is enabled but whose queue is not running answers `running: false`
  rather than crashing, so a stopped queue reads as stopped and not as a dead door.
  `status_fun` is injectable so the shape is assertable without a running queue.
  """
  @spec triage_status_response(map(), (-> map() | nil)) :: map()
  def triage_status_response(message, status_fun \\ &live_triage_status/0) do
    payload =
      case status_fun.() do
        summary when is_map(summary) ->
          summary
          |> Map.new(fn {k, v} -> {to_string(k), triage_value(v)} end)
          |> Map.merge(%{"enabled" => BotArmyLlm.TriageAdmission.enabled?(), "running" => true})

        nil ->
          %{"enabled" => BotArmyLlm.TriageAdmission.enabled?(), "running" => false}
      end

    capacity_response("llm.triage.status.response", payload, message)
  end

  @triage_modes %{"cloud" => :cloud, "triage" => :triage, "auto" => :auto}

  @doc """
  The `llm.triage.mode` answer. `mode` is `cloud`, `triage` or `auto`: the first two pin the queue
  there whatever the breakers say, `auto` hands the decision back. A request with no mode pins
  nothing and reads the current mode and pin. Anything else is refused by name. `pin_fun` and
  `status_fun` are injectable so the shape is assertable without a running queue.
  """
  @spec triage_mode_response(map(), (atom() -> :ok | {:error, term()}), (-> map() | nil)) :: map()
  def triage_mode_response(
        message,
        pin_fun \\ &live_triage_pin/1,
        status_fun \\ &live_triage_status/0
      ) do
    request = message["payload"] || message
    request = if is_map(request), do: request, else: %{}
    requested = Map.get(request, "mode")

    payload =
      cond do
        status_fun.() == nil ->
          %{"ok" => false, "running" => false, "error" => "the triage queue is not running"}

        not Map.has_key?(request, "mode") ->
          triage_mode_payload(status_fun.())

        Map.has_key?(@triage_modes, requested) ->
          case pin_fun.(Map.fetch!(@triage_modes, requested)) do
            :ok -> triage_mode_payload(status_fun.())
            {:error, reason} -> %{"ok" => false, "error" => inspect(reason)}
          end

        true ->
          %{"ok" => false, "error" => "mode must be one of cloud, triage, auto"}
      end

    capacity_response("llm.triage.mode.response", payload, message)
  end

  defp triage_mode_payload(summary) do
    %{
      "ok" => true,
      "running" => true,
      "mode" => triage_value(summary.mode),
      "pin" => triage_value(Map.get(summary, :pin))
    }
  end

  defp live_triage_pin(mode) do
    BotArmyLlm.TriageQueue.pin(mode)
  catch
    :exit, _ -> {:error, :queue_not_running}
  end

  defp live_triage_status do
    if Process.whereis(BotArmyLlm.TriageQueue) do
      try do
        BotArmyLlm.TriageQueue.status()
      catch
        :exit, _ -> nil
      end
    end
  end

  defp triage_value(v) when is_atom(v) and not is_boolean(v) and not is_nil(v), do: to_string(v)
  defp triage_value(v), do: v

  defp handle_contribution_get(message, reply_to) do
    payload = message["payload"] || message
    days = contribution_days(payload["days"])

    reply =
      try do
        %{since: since, until: until, counting_since: first, rows: rows} =
          BotArmyLlm.Contribution.totals(days)

        %{
          "ok" => true,
          "days" => days,
          "since" => Date.to_iso8601(since),
          "until" => Date.to_iso8601(until),
          "counting_since" => first && Date.to_iso8601(first),
          "hosts" => Enum.map(rows, &Map.new(&1, fn {k, v} -> {Atom.to_string(k), v} end))
        }
      rescue
        error ->
          Logger.error("Contribution query failed: #{Exception.message(error)}")
          %{"ok" => false, "error" => "contribution query failed"}
      end

    publish_reply(
      reply_to,
      Map.merge(reply, %{
        "event" => "llm.contribution.response",
        "event_id" => message["event_id"],
        "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601(),
        "source" => "bot_army_llm",
        "schema_version" => "1.0"
      })
    )
  end

  defp contribution_days(n) when is_integer(n) and n in 1..365, do: n
  defp contribution_days(_), do: 7

  defp handle_capacity_status(message, reply_to) do
    publish_reply(
      reply_to,
      capacity_response("llm.capacity.status.response", NodeQueue.capacity_status(), message)
    )
  end

  defp handle_capacity_pause(message, reply_to) do
    payload = message["payload"] || message

    case NodeQueue.pause(payload["reason"],
           ttl_ms: payload["ttl_ms"],
           by: payload["by"]
         ) do
      :ok ->
        publish_reply(
          reply_to,
          capacity_response("llm.capacity.pause.response", NodeQueue.capacity_status(), message)
        )

      {:error, reason} ->
        publish_reply(
          reply_to,
          capacity_response(
            "llm.capacity.pause.response",
            %{"ok" => false, "error" => to_string(reason)},
            message
          )
        )
    end
  end

  defp handle_capacity_resume(message, reply_to) do
    case NodeQueue.resume() do
      :ok ->
        publish_reply(
          reply_to,
          capacity_response("llm.capacity.resume.response", NodeQueue.capacity_status(), message)
        )

      {:error, reason} ->
        publish_reply(
          reply_to,
          capacity_response(
            "llm.capacity.resume.response",
            %{"ok" => false, "error" => to_string(reason)},
            message
          )
        )
    end
  end

  # A lease on a node's GPU, so a big model can be expected to still be there.
  # See `BotArmyLlm.NodeReservation` for what a lease can and cannot stop.
  defp handle_node_reserve(message, reply_to) do
    payload = message["payload"] || message

    case reserve_args(payload) do
      {:ok, node, opts} ->
        case BotArmyLlm.NodeReservation.reserve(node, opts) do
          {:ok, lease} ->
            publish_reply(
              reply_to,
              capacity_response(
                "llm.node.reserve.response",
                %{"ok" => true, "reservation" => lease},
                message
              )
            )

          {:error, sentence} ->
            node_refusal(reply_to, "llm.node.reserve.response", sentence, message)
        end

      {:error, sentence} ->
        node_refusal(reply_to, "llm.node.reserve.response", sentence, message)
    end
  end

  defp handle_node_release(message, reply_to) do
    payload = message["payload"] || message

    case payload["node"] do
      node when is_binary(node) and node != "" ->
        case BotArmyLlm.NodeReservation.release(String.trim(node)) do
          {:ok, released} ->
            publish_reply(
              reply_to,
              capacity_response(
                "llm.node.release.response",
                Map.merge(node_status_payload(), %{"ok" => true, "released" => released}),
                message
              )
            )

          {:error, sentence} ->
            node_refusal(reply_to, "llm.node.release.response", sentence, message)
        end

      _ ->
        node_refusal(
          reply_to,
          "llm.node.release.response",
          "a release needs a node name, for example {\"node\": \"mini\"}",
          message
        )
    end
  end

  defp handle_node_status(message, reply_to) do
    publish_reply(
      reply_to,
      capacity_response(
        "llm.node.status.response",
        Map.merge(node_status_payload(), %{"ok" => true}),
        message
      )
    )
  end

  defp node_status_payload do
    BotArmyLlm.NodeReservation.status()
    |> Map.merge(%{"nodes" => reservation_nodes()})
  end

  # The names a caller may reserve, and whether they answer right now: a lease on
  # a node nobody can reach is a reservation of nothing.
  defp reservation_nodes do
    health_checker_module().node_status()
    |> Enum.map(fn node ->
      %{
        "name" => to_string(node.name),
        "healthy" => node.healthy,
        "reserved" => MapSet.member?(reserved_nodes(), to_string(node.name))
      }
    end)
  rescue
    _error -> []
  catch
    _kind, _reason -> []
  end

  defp node_refusal(reply_to, event, sentence, message) do
    publish_reply(
      reply_to,
      capacity_response(event, %{"ok" => false, "error" => sentence}, message)
    )
  end

  defp reserve_args(payload) do
    with {:ok, node} <- required_field(payload, "node"),
         {:ok, model} <- required_field(payload, "model"),
         {:ok, ttl} <- ttl_field(payload["ttl_ms"] || payload["ttl"]) do
      opts =
        [model: model, reason: payload["reason"], by: payload["by"]]
        |> Enum.reject(fn {_key, value} -> is_nil(value) end)

      opts = if is_integer(ttl), do: [{:ttl_ms, ttl} | opts], else: opts

      case payload["max_model_gib"] do
        gib when is_number(gib) -> {:ok, node, [{:max_model_gib, gib} | opts]}
        _ -> {:ok, node, opts}
      end
    end
  end

  defp required_field(payload, key) do
    case payload[key] do
      value when is_binary(value) ->
        case String.trim(value) do
          "" -> {:error, "\"#{key}\" is blank"}
          trimmed -> {:ok, trimmed}
        end

      nil ->
        {:error, "a reservation needs a \"#{key}\""}

      other ->
        {:error, "\"#{key}\" must be text, got #{inspect(other)}"}
    end
  end

  # "45m" is what a person types; 2700000 is what a lease stores. An unreadable
  # duration is a sentence, never a silent default: a lease the caller believed was
  # an hour long and was actually 45 minutes is worse than a refusal.
  @ttl_units %{"ms" => 1, "s" => 1_000, "m" => 60_000, "h" => 3_600_000}

  defp ttl_field(nil), do: {:ok, nil}

  defp ttl_field(value) when is_integer(value) and value > 0, do: {:ok, value}

  defp ttl_field(value) when is_binary(value) do
    case Regex.run(~r/^\s*(\d+)\s*(ms|s|m|h)?\s*$/, value) do
      [_, number, unit] -> {:ok, String.to_integer(number) * Map.get(@ttl_units, unit, 60_000)}
      [_, number] -> {:ok, String.to_integer(number) * 60_000}
      _ -> {:error, "unreadable ttl #{inspect(value)}; try 45m, 2h, or ttl_ms: 2700000"}
    end
  end

  defp ttl_field(value) do
    {:error, "unreadable ttl #{inspect(value)}; try 45m, 2h, or ttl_ms: 2700000"}
  end

  defp capacity_response(event, payload, message) do
    %{
      "event" => event,
      "event_id" => message["event_id"],
      "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "source" => "bot_army_llm",
      "source_node" => node() |> Atom.to_string(),
      "schema_version" => "1.0",
      "payload" => payload
    }
  end

  defp handle_chat_request_reply(subject, message, reply_to) do
    # Read the CALLER's fields, not the envelope's. A decoded envelope nests them
    # under "payload", so reading at this level silently yields an empty prompt and
    # drops every routing opt — and still answers, which looks like a content
    # problem rather than a plumbing one. The bridge survives this only because it
    # duplicates its fields top-level; nesting correctly must not be a penalty.
    payload = stamped_chat_payload(message, subject)

    wire = payload

    cond do
      prompt_for_chat(payload) == :missing ->
        publish_reply(reply_to, missing_prompt_reply(payload))

      not serve_here?(payload, subject) ->
        :deferred

      true ->
        case prepare_chat(payload) do
          {:ok, payload, runner} -> dispatch_chat(payload, runner, subject, reply_to, wire)
          {:refuse, reply} -> publish_reply(reply_to, reply)
        end
    end
  end

  @doc """
  Whether this proxy has any provider that could serve `payload` here and now.

  Every `llm_proxy` subscribes to every chat subject with no queue group (`llm.request.chat`,
  `pi-go.llm.request.chat*`, the lane subjects), so whichever node replies first speaks for
  the fleet. On 2026-12-16 `mini` had no healthy Ollama node — its pillar renders
  `OLLAMA_URL = http://127.0.0.1:11434` and an empty `OLLAMA_MINI_URL`, so it probed its own
  loopback as if it were `air` — and answered every request
  `{:degraded_provider, ":no_providers_available"}` in ~40 ms, always ahead of `air`'s working
  proxy. The fleet's LLM traffic failed for hours over a machine that was up and answering.

  So a proxy that cannot serve does not answer: silence is what lets the node that can answer
  win. The trade is deliberate and small — when *no* node can serve, the caller now waits out
  its own budget instead of being told in 40 ms, and no caller can be lied to about a request
  a peer would have completed.

  The same rule holds one level down, for a request that arrives with a model whose allowlist
  entry names a node: on 2026-12-20 mini passed this gate on its own loopback being healthy and
  then failed the pinned node it cannot reach (`OLLAMA_MINI_URL` is blank there by design), so a
  dream's `local_ollama` call was answered `:no_providers_available` while air was completing the
  same request. `LlmClient.reachable?/2` now asks the allowlist's node, not any healthy one.

  `LLM_STAY_SILENT_WITHOUT_PROVIDER=false` restores the old always-answer behaviour, which is
  right for a single-node deployment where there is no peer to defer to.
  """
  @spec serve_here?(map(), String.t()) :: boolean()
  def serve_here?(payload, subject) when is_map(payload) do
    if stay_silent_without_provider?() do
      lane = lane_for_chat_subject(subject, payload)

      prompt =
        case prompt_for_chat(payload) do
          {:ok, text} -> text
          :missing -> ""
        end

      opts =
        payload
        |> chat_opts(lane)
        |> Keyword.merge(
          failed_provider_chat_opts(payload, Map.get(payload, "prompt_context", %{}))
        )

      if BotArmyLlm.LlmClient.reachable?(prompt, opts) do
        true
      else
        Logger.warning(
          "llm_proxy #{node()}: no provider can serve #{subject} here — staying silent " <>
            "so that the node that can serve is the one that answers"
        )

        record_declined(payload, subject)
        false
      end
    else
      true
    end
  end

  # A silent node writes nothing on the chat path, so without this row a request that no node
  # served left no trace anywhere: the ledger's error count fell to zero while callers timed out.
  defp record_declined(payload, subject) do
    case BotArmyLlm.TokenAccounting.record(declined_usage(payload, subject)) do
      {:ok, _} -> :ok
      {:error, reason} -> Logger.warning("declined chat not recorded: #{inspect(reason)}")
    end
  rescue
    e -> Logger.warning("declined chat not recorded: #{Exception.message(e)}")
  end

  @doc """
  The `token_usage` row for a chat request this node declined: `outcome: "declined"`, no provider
  and no model (`"none"`, because both are required and neither ran), and the caller's request id
  when it sent one, so the row can be matched to the request that a peer may have answered.
  """
  @spec declined_usage(map(), String.t()) :: map()
  def declined_usage(payload, subject) when is_map(payload) do
    %{
      "event_id" => payload["request_id"] || Ecto.UUID.generate(),
      "event_type" => "llm.chat",
      "source" => "nats:" <> subject,
      "provider" => "none",
      "model" => "none",
      "tokens_input" => 0,
      "tokens_output" => 0,
      "outcome" => "declined",
      "error_type" => "no_provider_here"
    }
  end

  defp stay_silent_without_provider? do
    case BotArmyLlm.Config.get("LLM_STAY_SILENT_WITHOUT_PROVIDER") do
      value when value in ["false", "0", "no", "off", false] -> false
      _ -> true
    end
  end

  @doc """
  The text a chat request is asking about, or `:missing` when it names none.

  Two shapes are documented: the legacy `prompt_context.prompt` (what pi-go sends) and the
  Anthropic-style `system` + `messages`. A top-level `prompt` is read as a tolerant fallback,
  because it is what a caller reaches for first.

  This answers, deliberately, *before* a model runs. Measured 2026-12-11: a bare
  `{"request_id": …}` payload reached `llm_client.complete("", opts)`, the cloud model
  free-associated an answer about an image nobody sent, and the door replied with
  `content` and no error — so a smoke check that only asked "did a responder reply"
  stayed green over a door that had dropped the prompt. An empty prompt is a caller
  mistake, and the reply has to say so.
  """
  @spec prompt_for_chat(map()) :: {:ok, String.t()} | :missing
  def prompt_for_chat(message) when is_map(message) do
    prompt_context = Map.get(message, "prompt_context")
    messages = Map.get(message, "messages")

    [
      prompt_context |> prompt_context_text(),
      Map.get(message, "prompt"),
      messages |> messages_text()
    ]
    |> Enum.find_value(:missing, fn
      text when is_binary(text) ->
        if String.trim(text) == "", do: nil, else: {:ok, text}

      _ ->
        nil
    end)
  end

  def prompt_for_chat(_other), do: :missing

  defp prompt_context_text(%{} = context) do
    case Map.get(context, "prompt") do
      text when is_binary(text) -> text
      _ -> nil
    end
  end

  defp prompt_context_text(_other), do: nil

  # A message list names a prompt only if some message has content; an empty list does not.
  defp messages_text(messages) when is_list(messages) do
    messages
    |> Enum.flat_map(fn
      %{"content" => content} -> [content]
      _ -> []
    end)
    |> Enum.filter(&is_binary/1)
    |> Enum.join(" ")
  end

  defp messages_text(_other), do: nil

  @doc """
  The refusal for a chat request that names no prompt: `ok: false` and the field names the
  request should have carried. Public so the contract a caller receives is assertable without a
  broker — and so a caller can tell this apart from a completion without reading prose.
  """
  @spec missing_prompt_reply(map()) :: map()
  def missing_prompt_reply(payload) when is_map(payload) do
    %{
      "request_id" => payload["request_id"],
      "ok" => false,
      "error" => "missing_prompt",
      "code" => "validation_error",
      "expected" => "prompt_context.prompt, messages, or prompt"
    }
  end

  # `wire` is the request as it arrived, which a sealed request still carries as ciphertext. It is
  # what is recorded for a restart, so the plain text of a sealed request is never written down.
  defp dispatch_chat(payload, runner, subject, reply_to, wire) do
    cond do
      async_requested?(payload) ->
        publish_reply(reply_to, submit_chat_job(payload, subject, runner, durable: wire))

      BotArmyLlm.TriageAdmission.enabled?() ->
        lane = lane_for_chat_subject(subject, payload)

        :ok =
          BotArmyLlm.TriageAdmission.admit(
            payload,
            lane,
            [
              reply: fn map -> publish_reply(reply_to, map) end,
              compute: fn -> runner.(payload, subject) end
            ] ++ chat_admission_opts(payload)
          )

      true ->
        spawn(fn -> publish_reply(reply_to, runner.(payload, subject)) end)
    end
  end

  @doc """
  A chat payload ready to run, and the runner to run it with.

  A plain payload runs as it is. A sealed one (`"sealed"` envelope, see `BotArmyLlm.Sealed`) is
  opened in memory, must name a `request_id`, and must run locally (`"source": "local_ollama"` or
  `"model_type": "uncensored"`, checked after opening so the sealed fields cannot route it to a
  cloud provider). Its runner seals the answer's `content` back and never lets the private text
  reach a log, an error or the job store. Anything else is refused by name, before any model runs.
  """
  @spec prepare_chat(map(), (map(), String.t() -> map())) ::
          {:ok, map(), (map(), String.t() -> map())} | {:refuse, map()}
  def prepare_chat(payload, run \\ &run_chat/2) do
    if BotArmyLlm.Sealed.sealed?(payload) do
      case open_sealed_chat(payload) do
        {:ok, opened, ctx} -> {:ok, opened, sealed_runner(ctx, run)}
        {:error, reason} -> {:refuse, sealed_refusal(payload, reason)}
      end
    else
      {:ok, payload, run}
    end
  end

  @local_providers ["local_ollama", "ollama"]

  defp open_sealed_chat(%{"sealed" => envelope} = payload) do
    request_id = payload["request_id"]

    with true <-
           (is_binary(request_id) and request_id != "") || {:error, :sealed_needs_request_id},
         {:ok, inner} <-
           BotArmyLlm.Sealed.open(envelope, BotArmyLlm.Sealed.aad(:request, request_id)),
         opened = payload |> Map.delete("sealed") |> Map.merge(inner),
         :ok <- sealed_local?(opened) do
      {:ok, opened, %{request_id: request_id, kid: envelope["kid"]}}
    end
  end

  defp sealed_local?(p) do
    local = p["source"] == "local_ollama" or p["model_type"] == "uncensored"
    provider_ok = is_nil(p["provider"]) or p["provider"] in @local_providers

    if local and provider_ok, do: :ok, else: {:error, :sealed_requires_local}
  end

  defp sealed_refusal(payload, reason) do
    %{
      "request_id" => payload["request_id"],
      "ok" => false,
      "error" => sealed_error_code(reason),
      "sealed" => nil
    }
  end

  # The tag of an error tuple is ours; whatever follows it may quote a provider, so it is dropped.
  defp sealed_error_code(reason) when is_tuple(reason) and is_atom(elem(reason, 0)),
    do: Atom.to_string(elem(reason, 0))

  defp sealed_error_code(code) when is_atom(code), do: Atom.to_string(code)
  defp sealed_error_code(_), do: "sealed_error"

  @doc false
  # The runner for an opened sealed request: run it, then seal what came back. It catches its
  # own crashes so the job runner never logs an exception message that could quote the prompt.
  def sealed_runner(ctx, run) do
    fn payload, subject ->
      try do
        payload |> run.(subject) |> seal_chat_response(ctx)
      rescue
        _ -> sealed_failure(ctx, "crashed")
      catch
        kind, _ -> sealed_failure(ctx, "crashed (#{kind})")
      end
    end
  end

  @doc false
  def seal_chat_response(response, %{request_id: rid, kid: kid} = ctx) when is_map(response) do
    private = Map.take(response, ["content"])

    case BotArmyLlm.Sealed.seal(private, kid, BotArmyLlm.Sealed.aad(:response, rid)) do
      {:ok, env} ->
        response
        |> Map.drop(["content", "degrade_reason", "error"])
        |> Map.merge(%{"sealed" => env, "request_id" => rid})
        |> put_plain_error(response)

      {:error, reason} ->
        sealed_failure(ctx, sealed_error_code(reason))
    end
  end

  # A model-path error's text can quote a provider's body; a sealed reply says only that one happened.
  defp put_plain_error(sealed, %{"error" => _}),
    do: Map.merge(sealed, %{"ok" => false, "error" => "model_error"})

  defp put_plain_error(sealed, _), do: sealed

  defp sealed_failure(%{request_id: rid}, code),
    do: %{"request_id" => rid, "ok" => false, "error" => "sealed_" <> code, "sealed" => nil}

  @doc """
  Starts a chat request as a background job and returns the acceptance reply.

  Public and pure-ish (it starts work and returns immediately) so the accepted
  reply's shape is assertable without a broker. The caller reads the result with
  `llm.job.status` and the returned `job_id`; it can poll on its own schedule (see
  `BotArmyLlm.JobStore`), or wait to be told — a finished job also rings
  `BotArmyLlm.JobBell`, one message instead of hundreds.

  `runner` is the work itself, injectable so tests can exercise the job
  lifecycle without a provider round trip.
  """
  @spec submit_chat_job(map(), String.t(), (map(), String.t() -> map()), keyword()) :: map()
  def submit_chat_job(payload, subject, runner \\ &run_chat/2, opts \\ []) do
    job_id = Keyword.get(opts, :job_id) || JobStore.new_id()
    request_id = Map.get(payload, "request_id", UUID.uuid4())
    response_type = Map.get(payload, "request_type", "chat")
    lane = lane_for_chat_subject(subject, payload)
    durable = Keyword.get(opts, :durable)

    JobStore.create(job_id, %{
      subject: subject,
      lane: lane,
      request_id: request_id,
      submitted_at: DateTime.utc_now() |> DateTime.to_iso8601()
    })

    announce_local_wait(job_id, payload)

    if BotArmyLlm.TriageAdmission.enabled?() do
      # A restart forgets the queue, so the job is written down before the caller is told it was
      # accepted. A restored job is already on record.
      if durable && !Keyword.get(opts, :restored, false) do
        BotArmyLlm.DurableJobs.record(job_id, subject, lane, durable)
      end

      admit_job(job_id, payload, subject, lane, runner, durable)
    else
      spawn(fn -> run_job(job_id, payload, subject, runner) end)
    end

    %{
      "request_id" => request_id,
      "response_type" => response_type,
      "lane" => lane,
      "job_id" => job_id,
      "status" => "accepted",
      "poll_subject" => "llm.job.status"
    }
  end

  # Async jobs share the triage queue with sync requests: same lanes, same ranking, same mode. The
  # job id is the queue item id, and the answer lands in the job store.
  defp admit_job(job_id, payload, subject, lane, runner, durable) do
    settle = fn state -> if durable, do: BotArmyLlm.DurableJobs.finish(job_id, state) end

    :ok =
      BotArmyLlm.TriageAdmission.admit(payload, lane,
        id: job_id,
        ack: false,
        finish: settle,
        on_wait: fn info -> JobStore.touch(job_id, info) end,
        on_lost: fn reason ->
          JobStore.fail(job_id, "the request was lost before it finished: #{inspect(reason)}")
          JobBell.ring(job_id, "failed")
          settle.("failed")
        end,
        reply: fn result ->
          JobStore.complete(job_id, result)
          JobBell.ring(job_id, "completed")
        end,
        compute: fn ->
          if durable, do: BotArmyLlm.DurableJobs.mark_started(job_id)
          runner.(payload, subject)
        end
      )
  end

  @max_restore_attempts 5

  @doc """
  Puts every job recorded as pending back in the queue, oldest first. Run once when the bot starts.

  A job is opened again from its recorded wire form (a sealed one is still ciphertext there). A job
  that no longer opens is closed as failed, and one that has started `#{@max_restore_attempts}`
  times without ever finishing is closed too, so a request that crashes the bot cannot keep it
  restarting. Waiting through a restart does not count. Nothing is dropped for age: a job waits until it runs, fails or is cancelled.
  Returns `{:ok, %{restored: n, failed: n}}`, or `:error` when the database cannot be read yet.
  """
  @spec restore_jobs((map(), String.t() -> map())) ::
          {:ok, %{restored: non_neg_integer(), failed: non_neg_integer()}} | :error
  def restore_jobs(run \\ &run_chat/2) do
    with {:ok, jobs} <- BotArmyLlm.DurableJobs.pending() do
      {:ok,
       Enum.reduce(jobs, %{restored: 0, failed: 0}, fn job, acc ->
         case restore_job(job, run) do
           :ok -> %{acc | restored: acc.restored + 1}
           :failed -> %{acc | failed: acc.failed + 1}
         end
       end)}
    end
  end

  defp restore_job(%{attempts: attempts} = job, _run) when attempts >= @max_restore_attempts do
    Logger.error(
      "[Restore] job #{job.job_id} started #{attempts} times and never finished, closing it"
    )

    BotArmyLlm.DurableJobs.finish(job.job_id, "failed")
    :failed
  end

  defp restore_job(job, run) do
    case prepare_chat(job.payload, run) do
      {:ok, payload, runner} ->
        submit_chat_job(payload, job.subject, runner,
          job_id: job.job_id,
          durable: job.payload,
          restored: true
        )

        :ok

      {:refuse, _reply} ->
        Logger.error("[Restore] job #{job.job_id} no longer opens, closing it")
        BotArmyLlm.DurableJobs.finish(job.job_id, "failed")
        :failed
    end
  end

  # A local-only job has no cloud fallback — `provider_chain(:uncensored)` is
  # `[:ollama]` and stays that way when local nodes are loaded, because a cloud
  # model would substitute a policy for the content. So under load such a job
  # *waits*, and how long it has waited is exactly what the caller cannot see:
  # measured 2026-10-01, a three-word uncensored job sat `pending` for over ten
  # minutes while cloud-routed work finished in three seconds, and nothing in this
  # bot said why. The job is not failing, it is queueing, and one line at
  # submission is the difference between a mystery and a wait.
  defp announce_local_wait(job_id, payload) do
    with {:ok, type} <- ModelType.parse(Map.get(payload, "model_type")),
         true <- ModelType.local_only?(type),
         false <- LlmClient.local_load_acceptable?() do
      Logger.warning(
        "LLM job #{job_id} is #{type} and local nodes are loaded: it waits for a local " <>
          "node rather than being rerouted to a cloud provider, which is this type's promise"
      )
    else
      _other -> :ok
    end

    :ok
  end

  @doc """
  Whether a chat caller asked for the request to be backgrounded.

  Accepts `true` and `"true"`: pillar/config values arrive as strings in this
  fleet (`explicit_only: "true"`), and a caller that wrote `"true"` meant yes.
  """
  @spec async_requested?(map()) :: boolean()
  def async_requested?(payload) when is_map(payload),
    do: Map.get(payload, "async") in [true, "true"]

  def async_requested?(_other), do: false

  @doc """
  Builds the `llm.job.status` reply for a request message. Public and pure so the
  reply shape is assertable; the private handler only publishes it.

  Mirrors the bridge's `bridge.job.status`: `job_id`, `status`, `result`, `error`.

  Answers `:ignore` for a job id that names another node. Every llm_proxy receives every
  poll, and this node's table cannot hold that job, so a `job_not_found` from here is not
  an observation — it is a stranger answering a question only the owner can answer. The
  owner replies; the stranger stays quiet. See `BotArmyLlm.JobStore`.
  """
  @spec job_status_response(map()) :: map() | :ignore
  def job_status_response(message) do
    case job_id_from(message) do
      nil ->
        %{"ok" => false, "error" => "missing_job_id"}

      job_id ->
        if JobStore.owned_here?(job_id) do
          status_body(job_id)
        else
          :ignore
        end
    end
  end

  defp status_body(job_id) do
    case JobStore.get(job_id) do
      {:error, :not_found} ->
        %{"ok" => false, "error" => "job_not_found", "job_id" => job_id}

      {:ok, job} ->
        %{
          "ok" => true,
          "job_id" => job_id,
          "status" => Atom.to_string(job.status),
          "result" => job.result,
          "error" => job.error,
          "timestamp" =>
            DateTime.from_unix!(job.updated_at, :millisecond) |> DateTime.to_iso8601()
        }
        |> put_queue_progress(job)
    end
  end

  # A pending job that is waiting in the queue says so: where it stands, how long it has waited,
  # and when it was last confirmed held. A poller can then tell a long wait from a lost request,
  # and `retry_after_ms` grows with the line so a deep queue is not polled every few seconds.
  defp put_queue_progress(reply, %{status: :pending, meta: %{queue: queue}}) do
    reply
    |> Map.put("queue", %{
      "position" => queue.position,
      "depth" => queue.depth,
      "lane" => queue.lane,
      "waited_s" => queue.waited_s,
      "last_heartbeat_at" =>
        DateTime.from_unix!(queue.heartbeat_at, :millisecond) |> DateTime.to_iso8601()
    })
    |> Map.put("retry_after_ms", queue.position |> Kernel.*(4_000) |> max(30_000) |> min(600_000))
    |> Map.put(
      "message",
      "Still queued, #{queue.position} of #{queue.depth} in the #{queue.lane} lane, " <>
        "waiting #{div(queue.waited_s, 60)} min. Your request has not been forgotten."
    )
  end

  defp put_queue_progress(reply, _job), do: reply

  @doc """
  The `llm.job.cancel` answer: takes a job that is still waiting out of the queue and closes it.
  A job that is already running cannot be stopped, and an unknown one is reported as such.

  Like `job_status_response/1`, an id naming another node is `:ignore`: this node cannot
  cancel a job it does not hold, and saying so first would report a live job as unknown.
  """
  @spec job_cancel_response(map(), module()) :: map() | :ignore
  def job_cancel_response(message, queue \\ BotArmyLlm.TriageQueue) do
    case job_id_from(message) do
      nil ->
        %{"ok" => false, "error" => "missing_job_id"}

      job_id ->
        if JobStore.owned_here?(job_id) do
          cancel_body(queue, job_id)
        else
          :ignore
        end
    end
  end

  defp cancel_body(queue, job_id) do
    case safe_cancel(queue, job_id) do
      :ok ->
        JobStore.fail(job_id, "cancelled")
        JobBell.ring(job_id, "failed")
        BotArmyLlm.DurableJobs.finish(job_id, "cancelled")
        %{"ok" => true, "job_id" => job_id, "status" => "cancelled"}

      {:error, :not_waiting} ->
        %{
          "ok" => false,
          "job_id" => job_id,
          "error" => "not_waiting",
          "message" => "The job is not waiting in the queue: it is running, finished, or unknown."
        }

      {:error, :queue_not_running} ->
        %{"ok" => false, "job_id" => job_id, "error" => "the triage queue is not running"}
    end
  end

  defp safe_cancel(queue, job_id) do
    BotArmyLlm.TriageQueue.cancel(queue, job_id)
  catch
    :exit, _ -> {:error, :queue_not_running}
  end

  defp job_id_from(message) do
    payload = chat_payload(message)
    nested = Map.get(payload, "job_id")

    cond do
      is_binary(nested) -> nested
      is_map(message) and is_binary(Map.get(message, "job_id")) -> Map.get(message, "job_id")
      true -> nil
    end
  end

  # Runs one async job without the triage queue (triage off). Records the outcome.
  defp run_job(job_id, payload, subject, runner) do
    # Names this job for the per-node queue: a node being busy can then say
    # *which* job is why (see BotArmyLlm.NodeQueue.queued_label/0).
    Process.put(:llm_job_id, job_id)

    try do
      JobStore.complete(job_id, runner.(payload, subject))
      JobBell.ring(job_id, "completed")
    rescue
      error ->
        Logger.error("LLM job #{job_id} failed: #{Exception.message(error)}")
        JobStore.fail(job_id, Exception.message(error))
        JobBell.ring(job_id, "failed")
    catch
      kind, reason ->
        Logger.error("LLM job #{job_id} crashed (#{kind}): #{inspect(reason)}")
        JobStore.fail(job_id, "#{kind}: #{inspect(reason)}")
        JobBell.ring(job_id, "failed")
    end
  end

  # The work itself, with no reply and no job bookkeeping: it returns the response
  # map so the synchronous handler can publish it and the async job can store it.
  defp run_chat(payload, subject) do
    request_id = Map.get(payload, "request_id", UUID.uuid4())
    request_type = Map.get(payload, "request_type", "chat")
    lane = lane_for_chat_subject(subject, payload)
    reasoning_mode = Map.get(payload, "reasoning_mode")

    started_at = System.monotonic_time(:millisecond)
    record_lane_metric(:record_lane_request, lane)

    # Support both old format (prompt_context.prompt) and new format (system + messages)
    {result, _chat_opts, prompt_text} =
      if has_anthropic_format?(payload) do
        handle_anthropic_format(payload, lane, reasoning_mode)
      else
        handle_legacy_format(payload, lane, reasoning_mode)
      end

    response =
      case result do
        {:ok, resp} ->
          provider = Map.get(resp, :provider)

          %{
            "request_id" => request_id,
            "response_type" => request_type,
            "model_used" => Map.get(resp, :model_used, "auto"),
            "provider" => provider_name(provider),
            "execution" => ExecutionLane.classify(provider, Map.get(resp, :model_used)),
            "content" => Map.get(resp, :completion, ""),
            "cache_hit" => false,
            "lane" => lane,
            "latency_ms" => System.monotonic_time(:millisecond) - started_at,
            "tokens" => %{
              "input" => Map.get(resp, :tokens_input, 0),
              "output" => Map.get(resp, :tokens_output, 0)
            }
          }

        {:error, reason} ->
          maybe_fallback_chat_response(
            prompt_text,
            request_id,
            request_type,
            lane,
            started_at,
            reason
          )
      end

    record_lane_metric(:record_lane_latency, lane, response["latency_ms"])
    record_chat_outcome(request_id, response)
    record_chat_usage(request_id, subject, result, response)
    response
  end

  # The NATS chat path is where the fleet's LLM traffic actually goes, and until now it
  # wrote nothing to `token_usage` -- so `llm.usage.query` answered "0 calls" while the
  # proxy served thousands, and a weekly scorecard built on it could only print an empty
  # table. One row per request, success and failure alike, because a success rate whose
  # denominator is successes is 100% by construction.
  defp record_chat_usage(request_id, subject, result, response) do
    latency = Map.get(response, "latency_ms")
    tokens = Map.get(response, "tokens") || %{}

    attrs = %{
      "event_id" => request_id,
      "event_type" => "llm.chat",
      "source" => "nats:" <> subject,
      "model" => Map.get(response, "model_used") || "unknown",
      "tokens_input" => Map.get(tokens, "input") || 0,
      "tokens_output" => Map.get(tokens, "output") || 0,
      "latency_ms" => latency
    }

    attrs =
      case result do
        {:ok, _resp} ->
          Map.merge(attrs, %{
            "provider" => Map.get(response, "provider") || "unknown",
            "outcome" => "success"
          })

        {:error, reason} ->
          Map.merge(attrs, %{
            "provider" => "unknown",
            "outcome" => "error",
            "error_type" => chat_error_type(reason)
          })
      end

    case BotArmyLlm.TokenAccounting.record(attrs) do
      {:ok, _} -> :ok
      {:error, reason} -> Logger.warning("chat usage not recorded: #{inspect(reason)}")
    end
  rescue
    e -> Logger.warning("chat usage not recorded: #{Exception.message(e)}")
  end

  # The error type is a bucket, not the reason: a report groups by it, and an
  # `inspect/1` of a provider struct would make every bucket unique.
  defp chat_error_type(reason) do
    case reason do
      {:timeout, _} -> "timeout"
      {:http_error, status} when is_integer(status) -> "http_#{status}"
      {:stream_exception, _} -> "stream_exception"
      {:stream_exception, _, _} -> "stream_exception"
      {:no_provider_available, _} -> "no_provider"
      reason when is_atom(reason) -> Atom.to_string(reason)
      {tag, _} when is_atom(tag) -> Atom.to_string(tag)
      {tag, _, _} when is_atom(tag) -> Atom.to_string(tag)
      _ -> "error"
    end
  end

  defp record_chat_outcome(request_id, response) do
    # Record outcome: LLM chat quality
    try do
      was_successful =
        Map.get(response, "content") != "" and Map.get(response, "content") != nil

      model_used = Map.get(response, "model_used", "auto")

      BotArmyLibraryLearning.OutcomeTracker.record(
        request_id,
        "llm.chat_quality",
        model_used,
        if(was_successful, do: "success", else: "failure"),
        :llm_outcome_tracker
      )
    rescue
      _ -> :ok
    end
  end

  defp lane_for_chat_subject(subject, message) do
    payload_lane =
      case Map.get(message, "priority") do
        lane when lane in ["urgent", "interactive", "background"] -> lane
        _ -> nil
      end

    subject_lane =
      cond do
        subject == "pi-go.llm.request.chat.urgent" -> "urgent"
        subject == "pi-go.llm.request.chat.background" -> "background"
        subject == "pi-go.llm.request.chat.interactive" -> "interactive"
        true -> nil
      end

    payload_lane || subject_lane || "interactive"
  end

  defp failed_provider_chat_opts(message, prompt_context) do
    failed =
      (collect_failed_providers(prompt_context) ++ collect_failed_providers(message))
      |> Enum.map(&normalize_failed_provider_name/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()

    case failed do
      [] ->
        []

      providers ->
        [failed_providers: providers, provider_failed: List.last(providers)]
    end
  end

  defp collect_failed_providers(%{} = map) do
    Enum.flat_map(
      ["failed_providers", "provider_failed"],
      fn key ->
        case Map.get(map, key) do
          list when is_list(list) -> list
          value when is_binary(value) -> [value]
          _ -> []
        end
      end
    )
  end

  defp collect_failed_providers(_), do: []

  defp normalize_failed_provider_name(value) when is_binary(value) do
    value
    |> String.trim()
    |> String.trim_leading(":")
    |> String.downcase()
  end

  defp normalize_failed_provider_name(value) when is_atom(value),
    do: normalize_failed_provider_name(Atom.to_string(value))

  defp normalize_failed_provider_name(_), do: ""

  # Per-request routing controls that must survive from payload to provider opts.
  # "model" was silently dropped on this path while llm.prompt.submit honored it,
  # and "ollama_node" is what makes an explicit-only node (mini) addressable.
  # "model_type" is validated against a closed allowlist by model_type_opt/1
  # rather than passed through — it names a type, not an arbitrary atom.
  @chat_passthrough [{"model", :model}, {"ollama_node", :ollama_node}]

  # A caller may name a node, or ask this bot to pick one. The sentinel is resolved
  # here rather than in the caller so every bot shares one weighting and nobody has
  # to track which machines are up (see BotArmyLlm.NodeRotator).
  @rotation_sentinels ["round-robin", "rotate", "rotation"]

  # Controls a caller may write on the *envelope* rather than inside `payload`.
  # A well-formed envelope nests the caller's fields (see `Decoder`), so these are
  # the only request controls the bridge keeps at the outer level. Dropping them is
  # silent: the bridge's `"async": true` was read as absent, every Decision call
  # became a synchronous triage request, and the caller timed out on its own 10s
  # submit deadline while the async job it had asked for sat in the queue (measured
  # 2026-11-27 against `llm.request.chat`). The payload's own value wins; an
  # envelope may only supply a control the request body did not set.
  @envelope_controls ~w(async accepts_queued deadline_ms priority sender)

  @doc """
  Unwrap a decoded envelope down to the caller's payload.

  `Decoder.decode/1` returns the whole envelope, so a caller that nests its fields
  under `"payload"` — the contract shape — is invisible to code that reads the top
  level. The nested payload wins whenever it is a map; a bare payload map passes
  through unchanged, so both producer styles work.

  The envelope's own routing controls (`@envelope_controls`) are lifted into the
  payload when the payload does not set them, so a correct envelope is not served
  worse than a bare request.

  Public (and pure) for the same reason as `chat_opts/2`: a field read at the wrong
  level is silent, and silence here reads as a model problem — an empty prompt still
  gets a fluent answer.
  """
  @spec chat_payload(map()) :: map()
  def chat_payload(%{"payload" => payload} = envelope) when is_map(payload),
    do: lift_controls(envelope, payload)

  def chat_payload(message) when is_map(message), do: message
  def chat_payload(_other), do: %{}

  defp lift_controls(envelope, payload) do
    Enum.reduce(@envelope_controls, payload, fn key, acc ->
      case {Map.get(acc, key), Map.get(envelope, key)} do
        {nil, value} when not is_nil(value) -> Map.put(acc, key, value)
        _ -> acc
      end
    end)
  end

  @doc """
  Translate a chat payload's per-request routing controls into provider opts.

  Expects the caller's payload, not the raw envelope — pass `chat_payload/1` first.
  A routing control that is silently dropped here is invisible in the reply, which is
  exactly how "model" was lost on this path once already.
  """
  @spec chat_opts(map(), String.t()) :: keyword()
  def chat_opts(message, lane) when is_map(message) do
    # Tiered defaults keep foreground traffic snappy and background traffic cheaper.
    # Explicit caller options still win when present.
    defaults =
      case lane do
        "urgent" ->
          [temperature: 0.2, max_tokens: 400, allow_cloud_when_sensitive: false]

        "background" ->
          [temperature: 0.7, max_tokens: 250, allow_cloud_when_sensitive: true]

        _ ->
          [temperature: 0.5, max_tokens: 700, allow_cloud_when_sensitive: false]
      end

    lane_opts =
      Enum.reduce(defaults, [], fn {key, default}, acc ->
        value = Map.get(message, Atom.to_string(key), default)
        Keyword.put(acc, key, value)
      end)

    Enum.reduce(@chat_passthrough, lane_opts, fn {payload_key, opt_key}, acc ->
      case message |> Map.get(payload_key) |> trimmed_string() do
        nil -> acc
        value -> Keyword.put(acc, opt_key, resolve_routing_option(opt_key, value))
      end
    end)
    |> put_model_type(message)
    |> put_think(message)
    |> put_token_cap(message)
    |> put_source(message)
    |> put_caller(message)
    |> put_uncensored_tier(message)
    |> put_provider(message)
    |> put_route(message)
  end

  defp resolve_routing_option(:ollama_node, value) do
    if value in @rotation_sentinels, do: rotation_node(value), else: value
  end

  defp resolve_routing_option(_opt_key, value), do: value

  @doc """
  The node a rotation sentinel resolves to right now, or the sentinel itself.

  Public (and, modulo the health read, pure) for the same reason as `chat_opts/2`:
  a routing decision that cannot be inspected is indistinguishable from a routing
  decision that did not happen.

  Returning the sentinel unchanged when no node is healthy is deliberate. The
  provider layer then refuses with an unknown-node error, which is visible, rather
  than this function inventing a node that cannot answer — an empty rotation is a
  refusal, not a default.
  """
  @spec rotation_node(String.t()) :: String.t()
  def rotation_node(sentinel) do
    case eligible_nodes() do
      [] -> sentinel
      names -> rotator_module().next(names)
    end
  end

  # A node held by a reservation is not offered to the rotation. It is healthy
  # and reachable — it is busy holding a 21 GiB model for someone who is timing
  # their work against it, and a second model loaded beside it costs a reload
  # nobody can see (measured 2026-12-09: a 48s goal became 815s).
  @doc "Names dropped from rotation because a reservation holds them."
  def reserved_nodes do
    BotArmyLlm.NodeReservation.reserved_names() |> MapSet.new(&to_string/1)
  rescue
    _error -> MapSet.new()
  catch
    _kind, _reason -> MapSet.new()
  end

  # A failed health read is an empty rotation, never a guess — the same rule as
  # everywhere else in this fleet: an unreadable value is absent, not a default.
  defp eligible_nodes do
    reserved = reserved_nodes()

    health_checker_module().node_status()
    |> Enum.filter(&(&1.healthy and not MapSet.member?(reserved, to_string(&1.name))))
    |> Enum.map(& &1.name)
  rescue
    _error -> []
  catch
    _kind, _reason -> []
  end

  defp health_checker_module do
    Application.get_env(:bot_army_llm, :ollama_health_checker, BotArmyLlm.OllamaHealthChecker)
  end

  defp rotator_module do
    Application.get_env(:bot_army_llm, :node_rotator, BotArmyLlm.NodeRotator)
  end

  # A caller asks for a model *type* ("light"|"medium"|"heavy"|"uncensored").
  # Unknown values are dropped with a warning: `String.to_atom/1` on caller input
  # would let any producer mint atoms in the LLM bot, and silently reinterpreting
  # an unknown type would hide a typo behind a plausible answer.
  defp put_model_type(opts, message) do
    case message |> Map.get("model_type") |> BotArmyLlm.ModelType.parse() do
      {:ok, type} ->
        Keyword.put(opts, :model_type, type)

      :error ->
        case message |> Map.get("model_type") |> trimmed_string() do
          nil ->
            opts

          unknown ->
            Logger.warning(
              "llm.request.chat: ignoring unknown model_type #{inspect(unknown)} " <>
                "(allowed: #{Enum.map_join(BotArmyLlm.ModelType.all(), ", ", &Atom.to_string/1)})"
            )

            opts
        end
    end
  end

  # `source: "local_ollama"` asks for the local-only source (see BotArmyLlm.LocalOllama). It is a
  # closed allowlist like model_type; an unknown source is dropped with a warning rather than
  # minting an atom or quietly routing somewhere the caller did not ask for. `timeout_ms` only
  # means something to that source, so it rides along only with it.
  defp put_source(opts, message) do
    case message |> Map.get("source") |> trimmed_string() do
      nil ->
        opts

      "local_ollama" ->
        opts = Keyword.put(opts, :source, :local_ollama)

        case Map.get(message, "timeout_ms") do
          value when is_integer(value) and value > 0 -> Keyword.put(opts, :timeout_ms, value)
          _ -> opts
        end

      unknown ->
        Logger.warning(
          "llm.request.chat: ignoring unknown source #{inspect(unknown)} (allowed: local_ollama)"
        )

        opts
    end
  end

  @doc """
  Who sent a chat request, as one short label for log lines.

  Read from the envelope the sender wrote (`source`, `source_node`, `triggered_by`), because
  NATS itself carries no sender identity. A body without an envelope has no `source` that
  means "sender" (the sieve's `source` field is a routing choice), so it is labelled `bare`
  with the subject, and the `[BareRequest]` trace says more.
  """
  @spec caller_label(term(), String.t()) :: String.t()
  def caller_label(message, subject), do: caller_label(message, subject, Process.get(:llm_sender))

  @doc false
  def caller_label(message, subject, sender) do
    case sender do
      %{bot: bot} when is_binary(bot) -> "#{bot}@#{label_part(sender[:node])}"
      _ -> envelope_or_bare_label(message, subject)
    end
  end

  defp envelope_or_bare_label(%{"event_id" => _, "source_node" => node} = envelope, _subject) do
    source = label_part(envelope["source"])
    by = label_part(envelope["triggered_by"])
    "#{source}@#{label_part(node)}" <> if(by == "?" or by == source, do: "", else: " via #{by}")
  end

  defp envelope_or_bare_label(_message, subject), do: "bare:#{subject}"

  defp label_part(value) when is_binary(value) and value != "", do: String.slice(value, 0, 60)
  defp label_part(_value), do: "?"

  # The label rides in the payload under a reserved key and is overwritten on every request,
  # so a caller cannot choose its own. It is a log label, never a routing input.
  defp put_caller(opts, message) do
    case Map.get(message, "_caller") do
      value when is_binary(value) and value != "" -> Keyword.put(opts, :caller, value)
      _ -> opts
    end
  end

  # `uncensored_tier: "light" | "medium" | "heavy"` picks which of the pillar's uncensored models answers a
  # `model_type: "uncensored"` request. A closed allowlist like model_type: an unknown tier is dropped
  # with a warning, and a tier without the uncensored type means nothing, so it is not carried.
  defp put_uncensored_tier(opts, message) do
    case Map.get(message, "uncensored_tier") do
      nil ->
        opts

      value ->
        case BotArmyLlm.UncensoredTier.parse(value) do
          {:ok, tier} when is_map_key(message, "model_type") ->
            if Keyword.get(opts, :model_type) == :uncensored,
              do: Keyword.put(opts, :uncensored_tier, tier),
              else: opts

          {:ok, _tier} ->
            opts

          :error ->
            Logger.warning(
              "llm.request.chat: ignoring unknown uncensored_tier #{inspect(value)} " <>
                "(allowed: #{Enum.join(BotArmyLlm.UncensoredTier.tiers(), ", ")})"
            )

            opts
        end
    end
  end

  # The bot name a route is looked up by: the stamped `x-source-bot` header, else the envelope's own
  # `source`. Stamped over any caller-supplied value, like the caller label, and dropped when unknown.
  defp put_caller_bot(payload, message) do
    sender = Process.get(:llm_sender)

    bot =
      cond do
        is_map(sender) and is_binary(sender[:bot]) -> sender[:bot]
        is_map(message) and is_map_key(message, "event_id") -> label_part(message["source"])
        true -> nil
      end

    if is_binary(bot) and bot != "?",
      do: Map.put(payload, "_caller_bot", bot),
      else: Map.delete(payload, "_caller_bot")
  end

  # `provider` names where the request runs: one provider, or an ordered list. See BotArmyLlm.ProviderPin.
  # An unknown name is carried as a refusal, not dropped: a typo'd provider silently walking the default
  # chain is a routing change nobody asked for.
  defp put_provider(opts, message) do
    case Map.get(message, "provider") do
      nil ->
        opts

      value ->
        case BotArmyLlm.ProviderPin.parse(value) do
          {:ok, providers} -> Keyword.put(opts, :providers, providers)
          :error -> Keyword.put(opts, :providers, {:invalid, value})
        end
    end
  end

  # The calling bot's route (`llm:routes`) fills in what the request did not say. It never overrides a field
  # the request set, and applies nothing to a caller with no route.
  defp put_route(opts, message) do
    route = BotArmyLlm.ProviderPin.route_for(Map.get(message, "_caller_bot"))

    Enum.reduce(route, opts, fn
      {"provider", value}, acc ->
        if Keyword.has_key?(acc, :providers) or Keyword.has_key?(acc, :source),
          do: acc,
          else: put_provider(acc, %{"provider" => value})

      {"model", value}, acc when is_binary(value) ->
        if Keyword.has_key?(acc, :model), do: acc, else: Keyword.put(acc, :model, value)

      {"model_type", value}, acc ->
        if Keyword.has_key?(acc, :model_type),
          do: acc,
          else: put_model_type(acc, %{"model_type" => value})

      {"uncensored_tier", value}, acc ->
        if Keyword.has_key?(acc, :uncensored_tier),
          do: acc,
          else:
            put_uncensored_tier(acc, %{"model_type" => "uncensored", "uncensored_tier" => value})

      _other, acc ->
        acc
    end)
  end

  # `think` is Ollama's switch for hidden reasoning. Only a real boolean is passed on;
  # anything else leaves the model's own default alone.
  # A caller's own `max_tokens` is a promise about the answer's size, and Ollama only honours it if
  # it is told (`num_predict`). The lane defaults (250/400/700) are not the caller's word, so they
  # stay out: only a positive integer the request actually carried becomes `:token_cap`.
  defp put_token_cap(opts, message) do
    case Map.get(message, "max_tokens") do
      n when is_integer(n) and n > 0 -> Keyword.put(opts, :token_cap, n)
      _ -> opts
    end
  end

  defp put_think(opts, message) do
    case Map.get(message, "think") do
      value when is_boolean(value) -> Keyword.put(opts, :think, value)
      _ -> opts
    end
  end

  defp trimmed_string(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      other -> other
    end
  end

  defp trimmed_string(_value), do: nil

  @doc false
  @spec stamped_chat_payload(map(), String.t()) :: map()
  def stamped_chat_payload(message, subject) do
    message
    |> chat_payload()
    |> Map.put("_caller", caller_label(message, subject))
    |> put_caller_bot(message)
    |> route_triage(subject)
  end

  @doc """
  Fills a request's `priority` and `sender` from its calling bot's route (`llm:routes`) when the
  request set neither, so the pillar can say which bots are a person waiting and which are a batch,
  without a change to each bot. A request's own fields win, a lane named by the subject
  (`pi-go.llm.request.chat.urgent`) is not overridden, and a value that is not a lane or a sender
  is ignored rather than carried.
  """
  @spec route_triage(map(), String.t() | nil) :: map()
  def route_triage(payload, subject) do
    route = BotArmyLlm.ProviderPin.route_for(Map.get(payload, "_caller_bot"))

    payload
    |> fill_from_route("priority", route["priority"], @lanes, subject_lane?(subject))
    |> fill_from_route("sender", route["sender"], @senders, false)
  end

  defp subject_lane?(subject) when is_binary(subject),
    do: String.starts_with?(subject, "pi-go.llm.request.chat.")

  defp subject_lane?(_subject), do: false

  defp fill_from_route(payload, key, value, allowed, locked?) do
    if locked? or Map.has_key?(payload, key) or value not in allowed,
      do: payload,
      else: Map.put(payload, key, value)
  end

  @doc """
  What a sync chat request asks of the queue. Expiry is the point: a request still waiting when its
  caller has long since stopped listening is dropped, not run. A caller that said it accepts a queued
  reply (`accepts_queued`) is promised a job instead, so it is never expired.
  """
  @spec chat_admission_opts(map()) :: keyword()
  def chat_admission_opts(%{"accepts_queued" => true}), do: []

  def chat_admission_opts(payload),
    do: [expire_after_ms: BotArmyLlm.TriageAdmission.expire_after_ms(payload)]

  @doc """
  The caller's fields of a `llm.prompt.submit`, with who sent it stamped over anything the body
  claims: a log label, and the bot name a route is looked up by. Reads the envelope's payload when
  there is one, so an enveloped prompt's routing fields are not lost one level up.
  """
  @spec prompt_payload(map()) :: map()
  def prompt_payload(message) do
    message
    |> chat_payload()
    |> Map.put("_caller", caller_label(message, "llm.prompt.submit"))
    |> put_caller_bot(message)
    |> route_triage(nil)
  end

  defp prompt_opts(payload, model, allow_cloud, reasoning_mode) do
    routing = prompt_routing_opts(payload)

    [
      model: Keyword.get(routing, :model, model),
      allow_cloud_when_sensitive: allow_cloud,
      reasoning_mode: reasoning_mode
    ] ++ List.wrap(model_type_opt(payload)) ++ Keyword.delete(routing, :model)
  end

  @doc """
  Where a `llm.prompt.submit` runs, as options: the same `source`, `provider`, caller label and
  per-bot route the chat door honors, and nothing when the prompt names none of them.

  The prompt door used to read only `model`, so a bot that wanted its prompt on local models
  (`"source": "local_ollama"`) was silently sent down the default chain. A route's model fills in
  only when the prompt names no model of its own.
  """
  @spec prompt_routing_opts(map()) :: keyword()
  def prompt_routing_opts(payload) when is_map(payload) do
    routed =
      []
      |> put_source(payload)
      |> put_caller(payload)
      |> put_provider(payload)
      |> put_route(payload)

    if Map.has_key?(payload, "model"), do: Keyword.delete(routed, :model), else: routed
  end

  # Shared by the prompt path: a model type is a closed allowlist, and absent
  # means absent (no :model_type opt at all).
  defp model_type_opt(payload) do
    case payload |> Map.get("model_type") |> BotArmyLlm.ModelType.parse() do
      {:ok, type} -> {:model_type, type}
      :error -> nil
    end
  end

  defp has_anthropic_format?(message) do
    system = Map.get(message, "system")
    messages = Map.get(message, "messages")
    is_binary(system) and is_list(messages)
  end

  defp handle_anthropic_format(message, lane, reasoning_mode) do
    llm_client = Application.get_env(:bot_army_llm, :llm_client, BotArmyLlm.LlmClient)

    system = Map.get(message, "system")
    messages = Map.get(message, "messages")

    chat_opts =
      message
      |> chat_opts(lane)
      |> Keyword.merge(failed_provider_chat_opts(message, %{}))
      |> Keyword.put(:reasoning_mode, reasoning_mode)

    full_messages = [%{"role" => "system", "content" => system}] ++ messages

    result =
      try do
        BotArmyLlm.LocalQueueManager.increment()
        llm_client.complete_messages(full_messages, chat_opts)
      after
        BotArmyLlm.LocalQueueManager.decrement()
      end

    {result, chat_opts, ""}
  end

  defp handle_legacy_format(message, lane, reasoning_mode) do
    llm_client = Application.get_env(:bot_army_llm, :llm_client, BotArmyLlm.LlmClient)

    prompt_context = Map.get(message, "prompt_context", %{})

    # Same read as `prompt_for_chat/1`, which has already refused an empty one: a prompt the
    # caller sent at the top level must reach the model, not be dropped here after passing
    # the check.
    prompt =
      case prompt_for_chat(message) do
        {:ok, text} -> text
        :missing -> ""
      end

    chat_opts =
      message
      |> chat_opts(lane)
      |> Keyword.merge(failed_provider_chat_opts(message, prompt_context))
      |> Keyword.put(:reasoning_mode, reasoning_mode)

    result =
      try do
        BotArmyLlm.LocalQueueManager.increment()
        llm_client.complete(prompt, chat_opts)
      after
        BotArmyLlm.LocalQueueManager.decrement()
      end

    {result, chat_opts, prompt}
  end

  defp record_lane_metric(:record_lane_request, lane) do
    if Process.whereis(BotArmyLlm.Metrics) do
      BotArmyLlm.Metrics.record_lane_request(lane)
    end
  end

  defp record_lane_metric(:record_lane_latency, lane, latency_ms) when is_integer(latency_ms) do
    if Process.whereis(BotArmyLlm.Metrics) do
      BotArmyLlm.Metrics.record_lane_latency(lane, latency_ms)
    end
  end

  defp maybe_fallback_chat_response(prompt, request_id, request_type, lane, started_at, reason) do
    latency_ms = System.monotonic_time(:millisecond) - started_at

    if llm_capacity_error?(reason) do
      %{
        "request_id" => request_id,
        "response_type" => request_type,
        "model_used" => "deterministic_fallback",
        "provider" => "local_fallback",
        "execution" => "local",
        "content" => deterministic_fallback_content(prompt),
        "cache_hit" => false,
        "degraded" => true,
        "degrade_reason" => inspect(reason),
        "lane" => lane,
        "latency_ms" => latency_ms,
        "tokens" => %{"input" => 0, "output" => 0}
      }
    else
      %{
        "request_id" => request_id,
        "response_type" => request_type,
        "error" => inspect(reason),
        "cache_hit" => false,
        "lane" => lane,
        "latency_ms" => latency_ms
      }
    end
  end

  defp llm_capacity_error?(:no_providers_available), do: true
  defp llm_capacity_error?(:provider_not_configured), do: true
  defp llm_capacity_error?({:ollama_unavailable, _}), do: true
  defp llm_capacity_error?(_), do: false

  defp provider_name(provider) when is_atom(provider), do: Atom.to_string(provider)
  defp provider_name(provider) when is_binary(provider), do: provider
  defp provider_name(_provider), do: nil

  defp deterministic_fallback_content(prompt) when is_binary(prompt) do
    down = String.downcase(prompt)

    if String.contains?(down, "file writing") or
         String.contains?(down, "write files") or
         String.contains?(down, "write capability") do
      "LLM providers are temporarily unavailable, so I cannot verify runtime tool capability right now. " <>
        "Please run a quick direct capability probe in your agent runtime (for example a small temp file write/read test) and retry."
    else
      "LLM providers are temporarily unavailable. I can still return partial context and deterministic checks, " <>
        "or you can retry in a few seconds for full model-backed output."
    end
  end

  defp deterministic_fallback_content(_prompt) do
    "LLM providers are temporarily unavailable. Please retry in a few seconds."
  end

  defp publish_reply(reply_to, response) do
    case Jason.encode(response) do
      {:ok, body} ->
        case GenServer.call(Connection, :get_connection, 5000) do
          {:ok, conn} ->
            Gnat.pub(conn, reply_to, body)

          {:error, reason} ->
            Logger.error("Failed to get NATS connection for reply: #{inspect(reason)}")
        end

      {:error, reason} ->
        Logger.error("Failed to encode reply: #{inspect(reason)}")
    end
  end

  defp build_query_opts(payload) do
    opts = []

    opts =
      case payload["days"] do
        days when is_integer(days) and days > 0 -> Keyword.put(opts, :days, min(days, 365))
        _ -> opts
      end

    opts =
      if is_binary(payload["source"]) do
        Keyword.put(opts, :source, payload["source"])
      else
        opts
      end

    opts =
      if is_binary(payload["provider"]) do
        Keyword.put(opts, :provider, payload["provider"])
      else
        opts
      end

    opts
  end

  @doc """
  Route decoded message to appropriate handler based on event type.
  """
  def route_message(message) do
    event = message["event"]

    if is_binary(event) and String.starts_with?(event, "conv.") do
      ConversationHandler.handle_request(message)
    else
      route_by_event(event, message)
    end
  end

  defp route_by_event("llm.prompt.submit", message),
    do: PromptHandler.handle_submit(message)

  defp route_by_event("llm.skill.prompt.submit", message),
    do: PromptHandler.handle_submit(message)

  defp route_by_event("llm.inference.chain", message),
    do: InferenceHandler.handle_chain(message)

  defp route_by_event("llm.inference.converse", message),
    do: InferenceHandler.handle_converse(message)

  defp route_by_event("llm.response.parse", message),
    do: ResponseHandler.handle_parse(message)

  defp route_by_event("llm.vision.analyze", message),
    do: VisionHandler.handle_analyze(message)

  defp route_by_event("llm.embed.request", message),
    do: EmbeddingWorkerPool.enqueue(message)

  defp route_by_event("llm.embed.request.bulk", message),
    do: EmbeddingWorkerPool.enqueue(message)

  defp route_by_event("llm.rag.index", message),
    do: RAGHandler.handle_index(message)

  defp route_by_event("llm.rag.search", message),
    do: RAGHandler.handle_search(message)

  defp route_by_event("llm.rag.delete", message),
    do: RAGHandler.handle_delete(message)

  defp route_by_event("dispatcher.subtask.intent", message),
    do: SubtaskHandler.handle_subtask_intent(message)

  defp route_by_event(event, _message) do
    Logger.debug("Unknown LLM event type: #{event}")
  end
end
