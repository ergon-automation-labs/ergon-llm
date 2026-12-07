defmodule BotArmyLlm.TriageAdmission do
  @moduledoc """
  The seam between the chat request path and the triage queue.

  Off by default (`config :bot_army_llm, triage_enabled: false`). When on, a sync
  chat request is admitted to `BotArmyLlm.TriageQueue` instead of running at once.

  A caller that sets `"accepts_queued": true` gets a queued reply when the request is
  still waiting after `triage_ack_after_ms` (default 8000, keep it below that caller's
  timeout). Callers that do not set it never receive one, so a caller written for the
  answer-or-nothing contract is not broken by triage:

      %{"ok" => true, "status" => "queued", "request_id" => id, "job_id" => id,
        "retry_after_ms" => ..., "poll_subject" => "llm.job.status", "message" => "..."}

  The answer is then stored as a job under `job_id`, which is the request id, so it can
  be looked up later with `llm.job.status`. Whichever side claims the request first
  decides who answers: a request dispatched before the timer goes straight to the
  caller; one still waiting when the timer fires is answered by ack and finished as
  a job.

  Request fields the queue reads (all optional):

    * `"request_id"` — also the job id for queued requests.
    * `"sender"` — `"user"`, `"system"`, or `"automated"`; default `"system"`.
    * `"model_type"` — `"uncensored"` pins the request to local (`local_only`).
    * `"cloud_only"` — `true` marks a request that needs a cloud model; it waits in
      triage mode. Only an explicit flag does this, so no model name is guessed.

  Token estimate is the encoded payload size / 4, which is rough but good enough to
  keep large requests from jumping the line within a lane.
  """

  require Logger

  alias BotArmyLlm.{JobBell, JobStore, TriageQueue}

  @senders %{"user" => :user, "system" => :system, "automated" => :automated}
  @default_ack_after_ms 8_000
  @retry_after_ms 30_000

  @doc "Whether the triage queue is enabled for this node."
  def enabled? do
    default = Application.get_env(:bot_army_llm, :triage_enabled, false) == true

    case BotArmyLibraryRuntime.ConfigLoader.get("TRIAGE_ENABLED", nil) do
      nil -> default
      value -> String.downcase(to_string(value)) in ["true", "1", "yes"]
    end
  end

  @doc """
  Admit one request.

    * `reply` — `fn map -> :ok end`, publishes a reply to the caller.
    * `compute` — `fn -> map end`, runs the request and returns its reply map.
    * `server` / `ack_after_ms` — optional, for tests.

  Returns `:ok`.
  """
  @spec admit(map(), String.t(), keyword()) :: :ok
  def admit(payload, lane, opts) when is_map(payload) do
    reply = Keyword.fetch!(opts, :reply)
    compute = Keyword.fetch!(opts, :compute)
    server = Keyword.get(opts, :server, TriageQueue)
    ack_after = Keyword.get(opts, :ack_after_ms, ack_after_ms())

    id = Keyword.get(opts, :id) || request_id(payload)
    finish = Keyword.get(opts, :finish, fn _state -> :ok end)
    work = fn -> run_work(id, reply, compute, server, finish) end
    item = build_item(payload, lane, work) |> Map.put(:id, id)
    item = with_expiry(item, id, lane, reply, server, Keyword.get(opts, :expire_after_ms))
    item = with_on_lost(item, Keyword.get(opts, :on_lost))
    item = with_callback(item, :on_wait, Keyword.get(opts, :on_wait), 1)

    :ok = TriageQueue.enqueue(server, item)
    # Only callers that said they can handle a queued reply get one. Async jobs pass
    # ack: false, since their caller already has the job id.
    ack? = Keyword.get(opts, :ack, Map.get(payload, "accepts_queued") == true)

    if ack? do
      Task.start(fn -> maybe_ack(id, lane, reply, server, ack_after) end)
    end

    :ok
  end

  # What to do when the dispatch of this item dies or wedges. An async job's caller will only ever
  # poll, so without this it would see `pending` forever.
  defp with_on_lost(item, fun), do: with_callback(item, :on_lost, fun, 1)

  defp with_callback(item, key, fun, arity) when is_function(fun, arity),
    do: Map.put(item, key, fun)

  defp with_callback(item, _key, _fun, _arity), do: item

  @default_expire_ms 120_000

  @doc "How long a sync request may wait in the queue by default, before it is expired."
  def default_expire_ms do
    case BotArmyLibraryRuntime.ConfigLoader.get("TRIAGE_SYNC_EXPIRE_MS", nil) do
      nil -> Application.get_env(:bot_army_llm, :triage_sync_expire_ms, @default_expire_ms)
      value -> parse_ms(value, @default_expire_ms)
    end
  end

  @doc """
  How long a sync request waits in the queue before it is expired: the configured default, or the
  caller's own `"deadline_ms"` when that is shorter. A caller can only ask to be dropped sooner,
  never to hold a slot longer than the operator allows.
  """
  @spec expire_after_ms(map()) :: pos_integer()
  def expire_after_ms(payload) do
    default = default_expire_ms()

    case Map.get(payload, "deadline_ms") do
      ms when is_integer(ms) and ms > 0 -> min(ms, default)
      _ -> default
    end
  end

  defp parse_ms(value, default) do
    case Integer.parse(to_string(value)) do
      {ms, ""} when ms > 0 -> ms
      _ -> default
    end
  end

  # A sync request is answered when it runs; one still waiting when its caller has long since
  # given up is told so and dropped, so its work never runs for nobody. An async job names no
  # expiry: its caller holds a job id and will look.
  defp with_expiry(item, _id, _lane, _reply, _server, nil), do: item

  defp with_expiry(item, id, lane, reply, server, ms) do
    on_expire = fn ->
      if TriageQueue.claim(server, id, :dispatch), do: reply.(expired_map(id, lane))
    end

    item
    |> Map.put(:expire_after_s, max(div(ms + 999, 1000), 1))
    |> Map.put(:on_expire, on_expire)
  end

  @doc "The answer to a sync request that waited in the queue past its expiry."
  def expired_map(id, lane) do
    %{
      "ok" => false,
      "error" => "expired_in_queue",
      "request_id" => id,
      "lane" => lane,
      "message" =>
        "The request waited in the queue longer than it could be answered in time, so it was " <>
          "dropped rather than run for nobody. Ask again, or send it as an async job."
    }
  end

  @doc "Build the queue item for a request. Pure; exposed for tests."
  def build_item(payload, lane, work) do
    %{
      id: request_id(payload),
      lane: lane,
      caller: Map.get(payload, "_caller"),
      sender: Map.get(@senders, Map.get(payload, "sender"), :system),
      est_tokens: div(byte_size(Jason.encode!(payload)), 4),
      local_only: Map.get(payload, "model_type") == "uncensored",
      cloud_only: Map.get(payload, "cloud_only") == true,
      work: work
    }
  end

  @doc "The queued reply a caller gets when its request has waited past the ack window."
  def ack_map(id, lane) do
    %{
      "ok" => true,
      "status" => "queued",
      "request_id" => id,
      "job_id" => id,
      "lane" => lane,
      "retry_after_ms" => @retry_after_ms,
      "poll_subject" => "llm.job.status",
      "message" =>
        "The system is busy with higher-priority work, so your request is queued and will " <>
          "run when traffic is lower. Look it up with llm.job.status using job_id " <>
          "#{id}, or ask again with this request_id once retry_after_ms has passed."
    }
  end

  defp run_work(id, reply, compute, server, finish) do
    try do
      if TriageQueue.claim(server, id, :dispatch) do
        reply.(compute.())
        finish.("completed")
      else
        # The caller already has a queued reply; the answer goes to the job store.
        result = compute.()
        JobStore.complete(id, result)
        JobBell.ring(id, "completed")
        finish.("completed")
      end
    rescue
      error ->
        Logger.error("[TriageAdmission] request #{id} failed: #{Exception.message(error)}")
        JobStore.fail(id, Exception.message(error))
        JobBell.ring(id, "failed")
        finish.("failed")
    catch
      kind, reason ->
        Logger.error("[TriageAdmission] request #{id} crashed (#{kind}): #{inspect(reason)}")
        JobStore.fail(id, "#{kind}: #{inspect(reason)}")
        JobBell.ring(id, "failed")
        finish.("failed")
    end
  end

  defp maybe_ack(id, lane, reply, server, ack_after) do
    Process.sleep(ack_after)

    if TriageQueue.claim(server, id, :ack) do
      JobStore.create(id, %{subject: "chat", lane: lane, request_id: id, queued: true})
      reply.(ack_map(id, lane))
    end

    :ok
  end

  defp request_id(payload) do
    case Map.get(payload, "request_id") do
      id when is_binary(id) and id != "" -> id
      _ -> UUID.uuid4()
    end
  end

  defp ack_after_ms do
    Application.get_env(:bot_army_llm, :triage_ack_after_ms, @default_ack_after_ms)
  end
end
