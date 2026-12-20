# Local model routing: choosing a node, and not overloading it

Two separate questions, two separate mechanisms. Confusing them is how a bot ends
up hammering one machine with three copies of the same 17 GB model.

| Question | Module | Answers with |
|---|---|---|
| *Which* node can take this work? | `BotArmyLlm.OllamaHealthChecker` | a URL + model, or a refusal |
| *How much* work is that node already holding? | `BotArmyLlm.NodeQueue` | a slot, a wait, or a refusal |

Both are gated behind `BotArmyLlm.CircuitBreaker` at the provider level, and both
are inert for cloud providers: everything here is about the two local Ollama
nodes (`air`, `mini`).

## Asking for a node

`llm.request.chat` carries node targeting as a wire field, so no separate
subjects are needed — there is one llm bot:

```json
{
  "model_type": "uncensored",
  "ollama_node": "mini",
  "messages": [{ "role": "user", "content": "…" }]
}
```

`ollama_node` values:

| Value | Meaning |
|---|---|
| absent / `""` / `"auto"` | lowest-latency healthy node (explicit-only nodes excluded) |
| `"air"` / `"mini"` | that node, by name; bypasses latency ordering and the explicit-only filter |
| `"round-robin"` / `"rotate"` / `"rotation"` | the weighted rotation below |

An unknown name is inert: the rotator only ever returns a node the health
checker offered, so a typo'd weight cannot route work to nothing.

## Weighted round-robin

`BotArmyLlm.NodeRotator` alternates the healthy nodes on a schedule expanded from
`OLLAMA_ROUND_ROBIN_WEIGHTS` (default `air:2,mini:1` → `air, air, mini`). It is
opt-in per request; the *default* policy does not change.

```bash
# air's local 9B and mini's 27B, alternating
nats request llm.request.chat '{"payload": {"messages": [...], "model_type": "uncensored",
                                           "ollama_node": "round-robin", "async": true}}'
```

The model for `uncensored` comes from `OLLAMA_MODEL_UNCENSORED` per node
(`baytout3/qwen3.5-uncensored:9B` on air, `…:27B` on mini), so the rotation is
also a rotation of model sizes. `:uncensored` is **local-only and fail-closed**:
no local node, no answer, and emphatically no cloud fallback — that is what makes
it uncensored.

## The execution lane in a reply

`model_type` is a request, not a fact. `heavy` usually routes to cloud, but the
provider chain may fall back; `light` and `medium` may be served locally. A
completed `llm.request.chat` result therefore names the lane it actually used:

```json
{
  "model_used": "glm-5.1:cloud",
  "provider": "ollama",
  "execution": "cloud",
  "lane": "interactive",
  "latency_ms": 1840
}
```

`execution` is `"cloud"`, `"local"`, or `"unknown"`. It is derived from the
resolved provider and model, not from `model_type`. Ollama cloud models carry a
`-cloud` or `:cloud` suffix; `anthropic`, `openrouter`, and `blackbox` are cloud
by provider even when their model names have no suffix. A local/deterministic
fallback reports `"local"` with `"provider": "local_fallback"`.

The **lane** and the **execution** answer different questions:

| Field | Answers |
|---|---|
| `lane` | how urgent the request is (`urgent`, `interactive`, `background`) |
| `execution` | where the answer actually ran (`cloud`, `local`) |

Neither is a content policy. `model_type: "uncensored"` remains the local-only
promise; `execution` only tells a caller how long to wait for the answer it got.

## One generation at a time per node

A node has one GPU. A second concurrent generation does not go faster; it makes
both slower, and on a machine that is also somebody's laptop it makes the machine
unusable. `BotArmyLlm.NodeQueue` therefore admits, per node URL:

* `OLLAMA_NODE_MAX_CONCURRENCY` (default `1`) generations at once;
* at most `OLLAMA_NODE_MAX_WAITING` (default `2`) more waiting behind them, FIFO;
* `OLLAMA_NODE_MAX_WAIT_MS` (default `600000` — ten minutes, deliberately inside
  the 900 s a caller will poll before giving up) for a waiter, after which it is
  told `:queue_timeout`;
* a job arriving when the node is saturated **and** the wait list is full is
  refused with `:queue_full`.

Waiting is *per node*, so a busy mini never holds up air.

A refusal is shaped like a provider error, and that is deliberate: for a cloud-
eligible request the chain falls through to a cloud provider (no worse than
before), and for a **local-only** request there is nothing to fall through to —
the job fails and says so. An unbounded queue would instead look exactly like a
hang, which is the failure this exists to remove. The cause is preserved in the
log as `{:ollama_node_busy, :queue_timeout}`, not a bare timeout.

Both failure modes open rather than closed: if the gate is not running the work
runs anyway, and a holder that dies without releasing has its slot freed by a
monitor.

## Pausing local inference, and seeing the pressure

A queue bounds one node. It does not answer "may local inference use the machine
at all right now?" — so `NodeQueue` also has a **bounded pause**:

* `llm.capacity.pause` with `{"reason": "...", "ttl_ms": 900000, "by": "..."}`
  refuses new local work with `{:error, :paused}` and releases current waiters
  with the same reason. `ttl_ms` is clamped to **1 s .. 8 h**; the default is
  **15 min**.
* In-flight generations are **not killed**. Pause stops admission; it does not
  throw away work or leave Ollama holding a model for a caller that has gone.
* The pause expires on its own. A forgotten lever must not stop local inference
  forever.
* `llm.capacity.resume` lifts it immediately.
* `llm.capacity.status` returns counts and limits, not job ids or prompts:

  ```json
  {
    "available": true,
    "paused": false,
    "nodes": [{"node": "air", "running": 1, "waiting": 0,
               "max_concurrency": 1, "max_waiting": 2,
               "pressure": "busy"}],
    "totals": {"nodes": 1, "running": 1, "waiting": 0, "saturated": 0}
  }
  ```

`pressure` is `idle`, `queued`, `busy`, or `saturated`. When the gate is not
running the answer is `{"available": false, "reason": "node queue is not running"}`,
so a reader can say "unknown" instead of drawing an idle machine.

**This governs bot inference only.** `ollama launch claude` through the bridge's
`cli_invoker`, a pi session's own model use, and a direct CLI call do not pass
through `NodeQueue`. Controlling those needs the infra lever
(`OLLAMA_MAX_LOADED_MODELS=1`, `OLLAMA_NUM_PARALLEL=1`); the capacity subjects are
the honest view of the part the bot does control.

## Inspecting it

```bash
# who holds each node, and who is waiting behind them
ssh air 'E=$(printf %s "<base64 of: BotArmyLlm.NodeQueue.status()>"); \
  /opt/ergon/releases/llm_proxy/current/bin/llm_proxy rpc "$E"'
```

`status/0` returns a label per job — the `job_id` the caller already has, taken
from the job process by
[`NodeQueue.queued_label/0`](../lib/bot_army_llm/node_queue.ex) — so "mini is
busy" becomes "job `e0a21859…` is why mini is busy".

Log lines worth knowing:

| Line | Means |
|---|---|
| `LLM node <key> was busy: job <id> waited <n>ms for its slot` | a real wait, with its duration |
| `LLM node <key> refused job <id> after waiting <n>ms` | the wait budget expired |
| `LLM node <key> is saturated and its wait list is full — refusing job <id>` | refused outright |
| `LLM job <id> is uncensored and local nodes are loaded: it waits…` | logged at submit, before any waiting |

## Node URLs and fallback names

Each node is probed at a list of URLs (`OLLAMA_URLS`, `OLLAMA_MINI_URLS`), tried
in order, so the tailnet name can be followed by an off-tailnet name for the case
where Tailscale is the thing that is down. The preferred name is the **tailnet
MagicDNS name**, not the tailnet IP: the address is assigned to the node and has
to be re-pinned if the node is re-registered, while the name follows the machine.

Mini's list (`pillar/air.sls`) is, in order:

| Name | Why it is there |
|---|---|
| `abbys-mac-mini-2.tail5ab297.ts.net` | the MagicDNS name — follows the machine, not the address |
| `100.72.132.2` | the tailnet IP, for when DNS is the broken thing |
| `the-chosen-legend.local` (`192.168.1.15`) | mini's own LocalHostName — the off-tailnet path |

`mini.local` is **not** an off-tailnet name: it is a hand-written `/etc/hosts`
entry (`salt/air/hosts.sls`) that pins it to the tailnet IP, so it fails exactly
when the tailnet does. The machine's LocalHostName is `the-chosen-legend`.

**Several names, one GPU.** A probe settles on whichever name answers, so the URL
a call lands on moves; the *node* does not. The gate therefore keys slots by node
(`NodeQueue.key_for/1`, which asks `OllamaHealthChecker.owner_of_url/1`), and a
URL no node claims is its own key. Without that, a failover would hand out a
second slot on the one machine the gate exists to protect.

## A proxy that cannot serve does not answer

`llm.request.chat` and its lane subjects are request/reply services, so they are subscribed
without a queue group: a caller keeps the first reply, and queueing them would hand the work to
whichever instance happened to be connected rather than the one holding the model. The cost of
that choice is that **every** `llm_proxy` receives every request and the fastest reply wins.

Fastest is not a good proxy for *able*. On 2026-12-16 mini's only local node was its own
loopback mislabelled `air`, its health view called that node gone, and it answered every
request `{:degraded_provider, ":no_providers_available"}` in ~40 ms — ahead of air's working
proxy, for hours. Nothing was down except the responder's ability to serve.

So a proxy now asks `LlmClient.reachable?/2` before it answers a chat request, and stays silent
when the answer is no:

```elixir
reachable?("hello", [])
#=> false        # chain is [:ollama] and no local node will take the turn
reachable?("hello", ollama_node: "mini")
#=> false        # the node the caller pinned is the node that has to answer
reachable?("hello", providers: [:local_ollama], model: "qwen4:35b-a3b-q4_K_M")
#=> false on mini # the allowlist pins that model to node "mini", which mini has no URL for
#=> true  on air  # air reaches mini's Ollama over the tailnet
```

A `local_ollama` model carries its node in the allowlist (`LOCAL_OLLAMA_MODELS`), not in the
caller's options, so the check resolves the entry first (`LocalOllama.resolve/1`) and asks about
the nodes `local_ollama_target/1` would actually ask about. Asking the implicit question instead
("is any node healthy here") answers for a turn nobody will run: on 2026-12-20 mini's own
loopback said yes and the pinned node then failed `{:node_not_configured, "mini"}`, for a prompt
air was completing. A model the allowlist does not know, or an empty allowlist, is still answered
— every proxy holds the same list, so that refusal is a fact about the request.

The question is asked through the same chain the request would run through, so `provider:`,
`source:` and `:uncensored` pins are honoured instead of being rerouted. It is deliberately
one-sided: a wrong `false` silences a working proxy, a wrong `true` only means "answer as
before" — so a health checker that is absent, busy or wedged counts as reachable, and the check
never raises.

`LLM_STAY_SILENT_WITHOUT_PROVIDER=false` restores the always-answer behaviour. That is the right
setting for a single-node deployment, where there is no peer to defer to and a fast honest
error beats a caller waiting out its budget.

The same gate covers `llm.prompt.submit`, the door bots use to ask for a prompt rather than a
chat, and for the same reason: it is also subscribed without a queue group, so a proxy that
cannot serve must not be the one that answers. It was ungated until 2026-12-20, and mini killed
a dream job with `:no_providers_available` while air finished the identical prompt 179 s later.
`run_prompt_door/5` takes `serve?: false` for a single-node deployment.

Each deferral logs one `no provider can serve <subject> here — staying silent` warning, which is
the signal that a node has left the pool. A door that has gone quiet shows up in
`make health-census` as a door with fewer answers, not as an error.

## See also

* `docs/KNOWN_ISSUE_*` in the monorepo for the queueing incidents that motivated
  this (a three-word uncensored job sat `pending` for over ten minutes).
* `bot_army_infra/pillar/air.sls` — `llm:ollama` and `llm:ollama_mini`. Mini's
  node config deliberately lives *outside* `llm:ollama`, which the live-only
  `air-secrets.sls` shadows.
