# Current status and roadmap

Updated 26 November 2026. This is the single active product/status document.
Implementation detail belongs in package references; completed plans and previous
scope agreements remain in the [archive](../archive/README.md).

## Product boundary

Loom is the shared workflow engine/service for agentic applications. Applications
own intent, planning, agent prompts, domain operations, authentication and business
data. Loom supplies durable execution, scoped control/query APIs, scheduling,
approvals, accounting and evidence. Agents should be able to discover, author,
validate, test, deploy and diagnose workflows through documented public interfaces.
Humans retain policy, approval and oversight.

Embedded and shared-service deployment are both supported. Products consume the
same execution contracts; they do not need to copy the scheduler or workflow store.
Jarvis is planned as a separate application using Loom and Airlock. It is not part
of this repository's release. Atomic production rollout and legacy retirement are
deferred; recorded compatibility checks do not imply a production cutover.

## Shipped and implemented

| Area | Current status and source of truth |
| --- | --- |
| Platform release | [v0.1.0](../releases/v0.1.0.md) is tagged and released; later `main` changes are not retroactive release evidence. |
| Engine and persistence | PostgreSQL-only durable runtime, schema 18, explicit ETS fixtures, versioned commands/receipts and scoped authorization. [Configuration](../configuration.md) |
| Workflow execution | Dependencies, approvals, loops, signals, children, effect recovery and accounting. Automatic step retry with exponential backoff for definite failures of read-only/idempotent operations, and of billable ones with host consent and settled usage, is on `main` after v0.1.0. [Execution primitives](../execution-primitives.md), [automatic retry](../../packages/loom_elixir/README.md#automatic-retry-with-backoff) |
| Service and workers | Authenticated HTTP/JSON/SSE, independent client, worker routing/claims, multi-scope worker credentials, journals and bounded recovery. [Server](../../packages/loom_server/README.md) |
| Authoring | CLI/MCP catalogue, advanced workflow schemas, diagnostics, deterministic fixtures, immutable artifacts and reviewed promotion. [Authoring](../authoring.md) |
| Scheduling | IANA timezone cron rules, retained rule snapshots, DST policy, interval schedules and one-off runs. [Scheduling](../scheduling.md) |
| Operations | Pools, Airlock adapter, verified archives, retention, controlled restore, drain and credential rotation. [Operations](../operations.md) |
| Execution accounting | Stable-call reservations/capture, unknown liability, Airlock outbox and optional durable product settlement/no-start acknowledgements. Retail billing stays application-owned. [Reference](execution-accounting.md) |
| Coordinator HA | Opt-in two-candidate profile with PostgreSQL ownership fencing. [HA](../high-availability.md) |
| Dashboard | Run/evidence views, operational controls, stable navigation, persistent disclosures, sectioned Settings and an illustrated built-in user handbook. [Dashboard](../dashboard.md) |
| Coding application | Existing Loom Code package uses public SDK contracts and gated local branch publication. [Coding workflows](../coding-workflows.md) |

The four former release batches are historical milestones. Authoring tooling and
timezone scheduling were delivered; coordinator HA has a bounded tested profile;
live provider/Atomic migration work was deferred when the platform release scope
was selected. These are not four unfinished feature phases to restart.

## Remaining qualification work

| Gate | Evidence still needed |
| --- | --- |
| Independent agent authoring | Reproducible trials using independent agent clients, agreed model/spend limits, frozen tasks and judges, and retained successes, failures and interventions. Deterministic fixtures already pass; model success rates remain unmeasured. |
| Live providers | Execution, cancellation, cleanup and actual usage/accounting evidence from the chosen runtime and deployment. Adapter fixtures cannot establish these live guarantees. |
| HA deployment | Separate-host redundancy, network failure behavior and database promotion in the intended topology. Existing evidence covers two processes on one machine and one PostgreSQL primary. |
| Scale and endurance | Larger retained-history profiles and longer soaks with declared thresholds and actual resource measurements. The recorded ten-minute HA run is not an unrestricted capacity claim. |
| External application migration | Reviewed histories, bounded cohort selection, deployment evidence, rollback and observed drain before any legacy retirement. This requires work and authorization in the owning application repository. |

These gates remain open follow-up work, not hidden prerequisites for using v0.1.0
within its documented profile. See the [evidence index](qualification/README.md)
for candidates, failed attempts, measured limits and retained reports.

## Competitive parity and agent execution plan

Agreed direction, 22 November 2026: reach parity with Hatchet, Trigger.dev, Inngest
and Temporal on the capabilities evaluators check first, and lead on safe recovery
of external effects, evidence-bound approvals, per-call spend control and resumable
streams. Earlier competitive research is in the archive
([competition](../archive/design/agentic-infrastructure-competition.md),
[Hatchet coverage](../archive/design/hatchet-agentic-coverage-2026-10-01.md)); it
predates the shared service, signals, child joins and cron.

Every item keeps the existing rule: an uncertain effect is never replayed
automatically. Status is **shipped on main**, **proposed** (design exists) or
**planned** (agreed, not yet designed).

| Phase | Item | Status |
| --- | --- | --- |
| 1. Basics | Automatic retry with backoff for definite failures of read-only/idempotent steps, and of billable steps with host consent and settled usage; worker `retryable: false` and `retry_after_ms` | Shipped on main |
| 1. Basics | Sleep step; wait timeout as a routable outcome; `run_if` conditional steps with a `skipped` status | Shipped on main |
| 1. Basics | One-off scheduled submissions (`once: true` schedules) | Shipped on main |
| 1. Basics | Failure, suspension, approval and budget notifications, committed with their transition and delivered at least once to a host `Loom.Notifier` | Shipped on main |
| 1. Basics | Pause one workflow definition: bounded FIFO hold with rate-limited release, release-time deadlines, max hold age and cancellable held runs (or reject mode); scoped Prometheus workflow gauges | Shipped on main |
| 2. Agent model | Agent step contract J1: journaled model/tool calls reused across attempts and automatic replacement of a lost worker (schema 16) | Shipped on main ([contract](design/agent-step-contract.md)) |
| 2. Agent model | Agent step contract J2: in-code sleeps and waits that free the worker and resume on a new attempt | Shipped on main |
| 2. Agent model | Agent step contract J3: runtime spawn and join of declared child definitions | Shipped on main |
| 2. Agent model | Declarative `map` step: one child run per item of a dependency's list output (at most 64), joined in order, with `fail` or `continue` on item failure | Shipped on main ([fan-out](../execution-primitives.md#fan-out-over-a-list)) |
| 2. Agent model | First non-Elixir worker SDK: [Python](../../packages/loom_python/README.md), standard library only, journaled steps, sleeps, waits, spawn/join; release demo kills a worker after three calls | Shipped on main |
| 3. Applications | Durable run output streams resumable by sequence (schema 17), long-poll JSON/SSE reads, and the [JavaScript client](../../packages/loom_js/README.md) | Shipped on main |
| 3. Applications | Event triggers: publish one event to start every matching workflow, with payload filters and event-ID deduplication | Shipped on main |
| 3. Applications | [Synchronous request/response](../execution-primitives.md#synchronous-requests) into a step waiting in code, recorded before delivery so retries return the same response; requests to a busy step queue (in order, 32 per step) for its next wait for the name; Go `Respond`; request values and responses go through the client codec | Shipped on main |
| 3. Applications | Agent-framework adapter: [Vercel AI SDK](../../packages/loom_js/README.md#vercel-ai-sdk) model calls (generate and stream) and tool executions journaled per call, reused after a lost worker, with divergence detection | Shipped on main |
| 4. Flow control | Input-derived concurrency keys with `queue`, `cancel_newest` and `cancel_in_progress`; per-key throttling and debounce; submission priority across flow queues, local capacity and remote claims. Tenant fairness was already provided by weighted remote pools | Shipped on main |
| 4. Flow control | Worker placement: required and preferred labels per operation step, and `soft`/`hard` sticky runs that keep later steps on the worker instance that ran the last; bulk submission of up to 100 runs with per-item results | Shipped on main |
| 4. Flow control | Second SDK: [JavaScript/TypeScript](../../packages/loom_js/README.md) run client and remote worker with journaled steps, sleeps, waits, spawn/join, placement labels and bounded concurrency; same kill-a-worker demo as Python | Shipped on main |
| 5. Execution | Push-based HTTP/serverless workers: Loom invokes a signed HTTPS endpoint per attempt, reusing claims, leases and the journal; JavaScript `createPushHandler` | Shipped on main: [design](design/push-workers.md), [guide](../push-endpoints.md); JavaScript and Python handlers, pausing before the deadline, 202 completion, address pinning, attempt evidence, inventory and metrics |
| 5. Execution | Qualified Airlock sandbox runner | Planned |
| 7. Parity | Event correlation: steps wait in code for a matching published event (`waitForEvent`), and definitions `cancel_on` matching events | Shipped on main |
| 7. Parity | Continue-as-new: a journaled step starts a successor run of the same definition with fresh journal and deadline (`continueAsNew`), linked by `continued_from` | Shipped on main |
| 7. Parity | On-failure handlers: a definition's `on_failure` definition runs once, durably, when a run fails, with the failed run's details | Shipped on main |
| 7. Parity | Per-step `timeout_ms` from dispatch: unclaimed remote attempts fail as `not_started`, running ones are stopped (reads fail) or recovered as lost workers | Shipped on main |
| 7. Parity | `sleepUntil` (absolute time recorded in the journal) and `ctx.log` structured logs in the run stream | Shipped on main |
| 7. Parity | Run tags: up to 16 per submission, in projections and as a list filter | Shipped on main |
| 7. Parity | Waitpoint tokens: a step creates a token whose URL delivers one signal without credentials | Shipped on main |
| 7. Parity | Run replay: a recorded run's definition again as a new run, with its input or a new one (`replayed_from`) | Shipped on main |
| 7. Parity | Run inbox for agent sessions: messages queue for a running run until a journaled step receives them (`receive`, with a non-blocking check for steering), alongside the output stream and waitpoints | Shipped on main |
| 7. Parity | OpenAI Agents SDK adapter (Python): journaled model responses (streamed or not), function tools and MCP tool calls keyed by call ID; `ctx.step_async` for asyncio code. JavaScript: MCP client tools journaled by `journaledTools` (tested with `@ai-sdk/mcp`) | Shipped on main |
| 7. Parity | SDK lifecycle hooks (JavaScript, Python): `onStart`, `onSuccess`, `onFailure`, `onWait`, `onComplete` and middleware around every attempt, for workers and push handlers | Shipped on main |
| 7. Parity | Run TTL: a submission's `ttl_ms` cancels a run still held by flow control or a definition pause as expired (`expired`, `expires_at_unix_ms`) | Shipped on main |
| 7. Parity | Go SDK (`packages/loom_go`, standard library only): worker, journal steps, pauses, inbox, children, stream and hooks; tested against the real host in the SDK harness | Shipped on main |
| 7. Parity | Mutable run metadata: steps (all SDKs) and the application set and delete keys of a run's JSON metadata, reported in its projection | Shipped on main |
| 7. Parity | Event batching: a trigger's `batch` starts one run per batch of matching events (size, timeout, per-key), sealed and submitted idempotently | Shipped on main |
| 7. Parity | [Payload encryption](../payload-encryption.md): a deterministic AES-256-GCM codec shared by the JavaScript, Python and Go SDKs encrypts inputs, step values, outputs, child inputs, stream data and messages end to end | Shipped on main |
| 7. Parity | [Worker versioning](../worker-versioning.md): runs pin to the scope's current worker build at submission (children inherit it), only workers reporting that build claim their attempts, `auto_upgrade` definitions follow the current build, and listing by `worker_build` shows what an old build must drain | Shipped on main |
| 7. Parity | [Inbound webhooks](../webhooks.md): Stripe, GitHub, Slack, Standard Webhooks and generic HMAC sources verified on the raw body (timestamp tolerance, secret rotation) and published as deduplicated events for triggers, waits and `cancel_on` | Shipped on main |
| 7. Parity | [Conditions](../execution-primitives.md#conditions): `in`/`not_in`, `gt`/`gte`/`lt`/`lte` (numbers, strings and ISO times), `exists`, `contains` and `starts_with` alongside equality, shared by `run_if`, trigger filters, waits in code and the new `cancel_on` `filter` | Shipped on main |
| 7. Parity | [Message-with-start](../execution-primitives.md#message-with-start): message the active run of a key or start it (signal-with-start on the inbox), with generations so concurrent first messages reach one run | Shipped on main |
| 7. Parity | [Rewind from a step](../execution-primitives.md#rewind-from-a-step): a finished run again as a new run from a chosen step, reusing the recorded results of every step outside it and the unchanged recorded calls inside it (Temporal reset, Inngest/Hatchet rerun from step); gates after a rerun step ask again | Shipped on main |
| 7. Parity | [Search attributes](../execution-primitives.md#searching-runs-by-metadata-and-input): list and count runs by up to 8 conditions on their metadata (set by steps or the application, searchable at once) and input, with every condition operator | Shipped on main |
| 7. Parity | [Alert channels](../../packages/loom_elixir/README.md#built-in-alert-channels): `Loom.Alerts` sends durable notifications to Slack, PagerDuty (incidents that resolve when the run recovers), Standard Webhooks-signed webhooks and email through the host mailer, routed by type, definition name and tags, with dashboard links | Shipped on main |
| 7. Parity | [Codec endpoint](../payload-encryption.md#viewing-encrypted-data-in-the-dashboard): the dashboard shows encrypted payloads decrypted in the user's browser by a customer-run endpoint (`createCodecServer`, Python `CodecServer`, Go `loom.CodecServer`), so Loom never sees keys or plaintext (Temporal's codec server) | Shipped on main |
| 7. Parity | [Local dev server](../getting-started.md#local-development-server): `mix loom.serve` serves a directory of workflow JSON in memory with dev tokens, and a virtual engine clock (`Loom.Clock`) that `advance`/`skip` routes and automatic skipping move, so sleeps, timeouts, backoffs and deadlines pass at once | Shipped on main |
| 7. Parity | [Condition groups](../execution-primitives.md#groups-or-across-fields): `any_of` / `all_of` groups (nested up to 4 levels, 32 conditions) wherever conditions are accepted, including `run_if` routing on several fields of a dependency's output, triggers, waits in code, `cancel_on` and run search | Shipped on main |
| 7. Parity | [Waiting discovery](../../packages/loom_server/API.md#waiting-discovery): workers long-poll `discover` and the engine wakes them the moment it queues an attempt (process groups, across connected nodes), replacing 500 ms polling in the JavaScript, Python and Go workers | Shipped on main |
| 7. Parity | [Queries](../execution-primitives.md#queries): read live state from a running step's code by name (`ctx.onQuery`, `client.query`), answered by the worker through a long poll; nothing is journaled | Shipped on main |
| 7. Parity | Stalled-run alerts: a `run_stalled` notification when a gate waits for approval, a step waits for a signal or message, or a run stays active longer than the host's thresholds, once per occurrence, through `Loom.Alerts` channels | Shipped on main |
| 7. Parity | [Shared rate limits](../execution-primitives.md#shared-rate-limits): named token-bucket limiters (requests, tokens, cost) shared by every run, keyed by input or tenant; steps wait at dispatch, and journaled code acquires units before each model call and settles actual usage (`ctx.rateLimit` / `settleRateLimit` in every SDK, and automatically per model call in the Vercel AI SDK and OpenAI Agents adapters), yielding the worker for long waits; operators change limiters at runtime with revisioned, receipted commands; Airlock's model gateway takes the same buckets for sandboxed workloads (429 with `retry-after` when short). Leads Hatchet (dispatch-time only), Inngest (run start only) and Temporal (none) | Shipped on main |
| 7. Parity | [Circuit breakers](../execution-primitives.md#circuit-breakers): named breakers shared by every run open after repeated dependency failures; steps and guarded journaled calls (every SDK and both AI adapters) wait without spending attempts or budget (or fail fast), one probe decides with doubling open periods, operators force one open or closed with receipted commands, and a `circuit_opened` notification reaches the alert channels. None of Temporal, Hatchet, Inngest or Trigger.dev has one built in | Shipped on main |
| 7. Parity | [Sagas](../execution-primitives.md#sagas-undo-completed-work): operation steps declare `compensate`, and journaled calls in every SDK register an undo with the call itself; a run ending failed, cancelled or rejected commits its compensation intent with that ending and one compensation run undoes every completed or uncertain unit newest first, strictly in order, with default retries, alerts and `compensation`/`compensates` links; rewinds rerun undone steps. Temporal leaves sagas to workflow code; Hatchet, Inngest and Trigger.dev have none built in | Shipped on main |
| 7. Parity | [Bad-deploy recovery](../worker-versioning.md#recovering-from-a-bad-build): one operator command rewinds the finished runs a bad worker build ran (pinned to it, or named) onto the current build, each from its own first bad step and rerunning every step that build touched, with a fresh journal, per-run receipts in a resumable bulk command, and a refusal while the bad build is still current (Temporal reset by bad binary) | Shipped on main |
| 7. Parity | [Failure test kit](../testing-failures.md): an instance with `fault_injection` makes the engine crash an attempt before, during or after a journaled call's commit, replace an outcome with uncertain or failed, expire a remote lease (zombie worker) or partition workers on the virtual clock, for embedded and remote workers alike, from `Loom.Testing` or the development server's `/v1/dev/faults` (JS and Python clients) | Shipped on main |
| 7. Parity | [Automatic restart recovery](../execution-primitives.md#restarts): after a restart, active runs resume when each in-flight attempt is remote (watched again; a gone worker's lease lapses into lost-worker recovery) or a journaled embedded attempt whose open calls are safe to repeat (replaced at once); others are suspended as before. Default `restart_recovery: :automatic`, pinned per run; `:explicit` keeps suspending every run. Shown by the [payment demo](../../examples/payment_demo/README.md) `--crash-loom` | Shipped on main |
| 7. Parity | [Pause and unpause a run](../execution-primitives.md#pausing-a-run): no new attempt starts, a running journaled step stops at its next call and yields (embedded and remote, every SDK), and unpausing resumes it without repeating recorded calls; status `paused`, survives restarts | Shipped on main |
| 7. Parity | [Bulk actions on a search](../execution-primitives.md#bulk-actions-on-a-search): cancel, pause, unpause, resume, retry, rewind (from each run's failed step by default) or message every run a search selects (status, exact name, tag, text, metadata/input conditions, worker build, time range), with a preview count and sample, bounded batches of up to 1000 targets fixed at acceptance, and per-run results (Temporal batch operations, Hatchet and Trigger.dev bulk actions) | Shipped on main |
| 7. Parity | [Rewind with corrected step inputs](../execution-primitives.md#rewind-from-a-step): `step_inputs` replaces the input of operation, service, child or map steps in the rewound run, reruns each corrected step with its dependents while reusing unchanged recorded calls, and reports `rewound_from.corrected_inputs` (Inngest and Trigger.dev replay with edited payloads, per step) | Shipped on main |
| 7. Parity | [Forking an active run](../execution-primitives.md#forking-a-run-that-is-still-active): `fork` (`POST /v1/runs/:run/fork`, rewind with `allow_active`) in every client starts a new run from a step of a run that is still running or waiting; finished steps outside the forked part are reused, a running one refuses (`step_still_running`), journaled steps copy the calls recorded at fork time (`forked_at_unix_ms`), and the original goes on | Shipped on main |
| 7. Parity | [Gradual build rollout](../worker-versioning.md#rolling-out-a-build-gradually): a worker build `ramp` pins a percent of new runs (by command ID) to a candidate build; with a `rollback` rule (min runs, max failure percent among runs its workers ran) Loom ends the ramp itself, records `rolled_back` and a `build_rolled_back` notification (own PagerDuty incident); promotion by making it current; `bad_build_is_ramping` guards recovery | Shipped on main |
| 7. Parity | [Tool approval](../execution-primitives.md#approving-tool-calls): `approval` on the Vercel AI SDK and OpenAI Agents adapters asks a person (`ask`) before chosen tools run, per tool or by a rule on the input; approve, decline or approve with corrected input; recorded so a retry never asks twice or runs a declined call, and the model is told when a call was declined (AI SDK `needsApproval`, Agents SDK `needs_approval`, Inngest AgentKit human-in-the-loop, made durable) | Shipped on main |
| 7. Parity | [Waiting for the first of several things](../execution-primitives.md#waiting-for-the-first-of-several-things): `waitAny` in every SDK waits in one journal entry for the first of up to 8 named branches (signals with schemas, the next message, events with filters) or a timeout, records the winner, stops the others listening and survives restarts (Temporal Selector, Restate `any`, Hatchet or-conditions) | Shipped on main |
| 7. Parity | [Moving a step's timer](../execution-primitives.md#moving-a-steps-timer): `reschedule_timer` (`POST /v1/runs/:run/reschedule`, every client) moves a sleeping or waiting step's wake time or timeout, earlier or later (`wake_at_unix_ms` or `delay_ms`, clamped to the run deadline), for sleep and wait steps and journaled sleeps, waits, questions, receives, event waits and rate-limit/circuit/backoff waits; the step then does what it would have at its own time, and the new time survives restarts | Shipped on main |
| 7. Parity | [Durable memory](../execution-primitives.md#durable-memory): keyed JSON state per scope in named stores that outlives runs; journaled `getMemory`/`putMemory`/`deleteMemory`/`updateMemory` in every SDK, applied in the commit that records the entry (read and written once under retries), store-wide revisions for compare-and-set (`expectedRevision`, a mismatch is a result in code and `stale_revision` over HTTP), listing by key prefix with cursors (`listMemory`, recorded in code), per-key expiry (`ttlMs`, swept), fresh reads on rewind, codec-encrypted values, removal with an expired scope, and `/v1/memory` for hosts (schema 18) (Restate virtual object state, Cloudflare Durable Object storage; Temporal and Hatchet have none) | Shipped on main |
| 7. Parity | [HTTP request steps](../execution-primitives.md#http-requests): `Loom.HTTP`, a built-in operation for host-registered destinations (base URL, method/path allowlist, secrets read at send time and never stored, a per-step idempotency key header), one request per attempt with no hidden resends or redirects, retryable 408/425/429/5xx with `Retry-After`, lost responses retried only for deduplicating destinations and uncertain otherwise, bounded responses, TLS verification; JSON definitions and the dev server's `operations.json` (Inngest `step.fetch`, Hatchet/Trigger.dev HTTP tasks) | Shipped on main |
| 7. Parity | [Detached runs](../execution-primitives.md#runtime-children-and-detached-runs): a journaled step's `spawn(..., detached: true)` (every SDK) starts a top-level run with its own deadline, budget and worker build that is not cancelled with its starter, reports `started_by`, is started once per entry, counts toward `max_children` and cannot be joined (Temporal parent close policy `ABANDON`) | Shipped on main |
| 7. Parity | [Schedule overlap policies](../scheduling.md#overlap): `buffer_one` keeps the newest occurrence due during an unfinished run and starts it when that run finishes, `cancel_other` also cancels the previous run (with the owner's `cancel` authority); replaced waiting occurrences are recorded `superseded`, pausing drops a waiting one, and the projection reports `buffered_sequence` (Temporal schedule overlap `BUFFER_ONE` and `CANCEL_OTHER`) | Shipped on main |
| 7. Parity | [Expiring submission idempotency](../../packages/loom_server/API.md#idempotency-window): `idempotency_window_ms` makes a command ID deduplicate only for a window after its run was created, then start a new run; exact sliding windows from two deterministic lookups, `idempotency_expires_at_unix_ms` on runs (Inngest idempotency period, Trigger.dev `idempotencyKeyTTL`, Hatchet deduplication windows) | Shipped on main |
| 7. Parity | [Delayed start](../../packages/loom_server/API.md#delayed-start): a submission's `start_at_unix_ms` or `delay_ms` holds the run until then, found through the store's due index (restart-safe, no scan), and admits it at that time through definition pauses and flow control with a fresh deadline; TTL counts from the start, cancellable while waiting (Trigger.dev `delay`, Hatchet scheduled runs, Temporal start delay) | Shipped on main |
| 7. Parity | [Code patch markers](../worker-versioning.md#changing-code-while-runs-are-in-flight): `patched(change_id)` in every SDK branches a journaled step for runs in flight: false when an earlier attempt went past the marker on older code (it recorded calls not yet replayed), true otherwise, recorded so every attempt agrees (Temporal `patched`/`getVersion`) | Shipped on main |
| 7. Parity | [Output validation](../execution-primitives.md#output-validation): `output_schema` on operation steps fails a malformed completed output retryably (usage kept) so the step's retry gets another answer, and on journaled calls (every SDK) records a mismatch as the call's failure, rerun on a later attempt; the input_schema subset of JSON Schema (structured-output validation for agents) | Shipped on main |
| 7. Parity | Full run clients in Python and Go (and JavaScript additions): submit and bulk submit with every submission option, get/list/wait-for, events, journal, stream, signal/cancel/resume at the current revision (retried when the run moved on), pause, rewind, replay, messages, queries, requests, metadata, bulk actions, read tokens, waitpoints and events, with the payload codec; end-to-end tests in each SDK | Shipped on main |
| 7. Parity | [Dashboard controls](../dashboard.md#take-an-action) for the round's features: pause and unpause on the run page, rewind from a step with a corrected input, the run's pause, detached origin and corrections shown, and cancel/pause/unpause all runs the list's filters select after a preview (host opt-in and authorization as for other actions) | Shipped on main |
| 7. Parity | [Resolve a stuck step](../execution-primitives.md#completing-or-skipping-a-stuck-step): an operator completes (with an output) or skips a step waiting with no attempt running, in an active or paused run, so its dependents proceed; recorded with actor and reason, policy action `resolve_step`; API, every client and the dashboard (Trigger.dev and Hatchet manual step completion) | Shipped on main |
| 7. Parity | [Schedules and event triggers in every client](../scheduling.md): create, list, read, enable or pause, trigger, backfill, history, receipts and scheduled runs, and event triggers (create with filters and batching, list, read, enable or disable) in the Python, JavaScript and Go clients, with revision-bound commands reading the current revision and retrying a stale one (Temporal schedule clients, Inngest and Trigger.dev cron and event APIs) | Shipped on main |
| 7. Parity | [Parallel calls in code](../execution-primitives.md#parallel-calls-in-code): `map` (items as journaled calls `key/i`, bounded concurrency, replayed per item, divergence on a changed list, first failure after the rest finish, attempt-ending pauses first, `settle` for per-item outcomes and `fail_fast` to stop starting calls after a failure), `parallel` (calls by key) and `fan_out` (a child run per input, joined) in Python, JavaScript, Go and Elixir (Inngest `Promise.all` steps, Hatchet bulk children, Temporal futures) | Shipped on main |
| 7. Parity | [Signal and message schemas](../execution-primitives.md#signal-and-message-schemas): wait steps (`signal_schema`), waits in code in every SDK and a run's inbox (`message_schema`) declare what they accept; Loom refuses non-matching signals and messages at the API (`signal_schema_mismatch`, `message_schema_mismatch`) so agent code only sees well-formed values; schemas validated where declared; the published definition schema regenerated (it also lacked `output_schema`) | Shipped on main |
| 7. Parity | [Definitions in code](../authoring.md#definitions-in-code): Python, JavaScript and Go builders for every workflow-v1 step kind and top-level field, with local ID, dependency and cycle checks, server validation against the visible catalogue, deterministic `<name>-<version>.json` files, export of several (with the dev server's `operations.json`) and module export commands; identical output across SDKs from one shared fixture (Temporal, Inngest, Hatchet and Trigger.dev define workflows in code) | Shipped on main |
| 7. Parity | [Large payloads](../payload-encryption.md#large-payloads): an offloading codec in Python, JavaScript and Go keeps values over a threshold in storage the user provides (`FileBlobStore`, or any put/get store such as S3) and sends Loom a content-addressed, integrity-checked reference, deterministic across attempts and identical across SDKs; composes with encryption so the store holds ciphertext; the dashboard's codec endpoint shows offloaded values (Trigger.dev large payload offloading, Temporal external payload storage) | Shipped on main |
| 7. Parity | [Test kits for Python, JavaScript and Go](../testing-failures.md#testing-workers-with-the-test-kit): `loom_worker.testing`, `loom-sdk/testing` and `loom_go/testkit` (with `Context.InterceptCalls` for mocks) run a workflow against the dev server with the handlers under test in-process: time skipped only while the run waits on time alone (new per-run `POST /v1/dev/time/skip` `workflow_id`), calls mocked by key and still journaled, real-execution counts, runs returned when waiting for a signal, answer or approval, faults; workers in every SDK now abandon an attempt Loom reports lost instead of reporting it (Temporal test environments, Inngest test engine) | Shipped on main |
| 7. Parity | [Replay checking](../worker-versioning.md#checking-a-change-against-recorded-runs): replay a recorded step of a real run against a handler's current code with no effects (`Loom.Testing.replay`, `replay` in Python and JavaScript, `Replay` in Go); every journal request is answered from the recording after the engine's own normalization and digest, and changed inputs, effects or kinds, calls added or dropped, and crashes are reported before deploy; patch markers answer as a real attempt (Temporal's replayer for non-determinism checks) | Shipped on main |
| 7. Parity | [Per-call retries](../execution-primitives.md#per-call-retries): a journaled call's own `retry` policy (the fields of a step's) runs it again after it raises without failing the attempt, repeating other calls or using the step's attempts; short backoffs wait in the worker, long ones pause the step durably; exhaustion is a step error the code handles; refused for uncertain mutations; every SDK, the API and the dashboard's Calls table (Temporal activity retry policies, Inngest and Hatchet per-step retries) | Shipped on main |
| 7. Parity | [Asking a person from agent code](../execution-primitives.md#asking-a-person-from-agent-code): `ctx.ask` in every SDK waits, without a worker, for an answer given with `Loom.answer`, `POST /v1/runs/:id/answers`, every client or the dashboard; the run lists open questions; answers are checked against an answer schema, journaled (no re-asking on replay), time out, survive restarts, and cannot be forged as signals; policy action `answer` (Inngest `waitForEvent` approvals, Trigger.dev waitpoints, LangGraph `interrupt`) | Shipped on main |
| 7. Parity | [Service calls across teams](../execution-primitives.md#service-calls-across-teams): a `service` step runs a workflow another team exposes (instance `services`), in that team's scope and under its actor, with host `call_service` policy, explicit `input_from` so only chosen values cross, its own deadline and budget, `called_by` provenance, isolation of the callee run from the caller, and cancellation that follows the caller (Temporal Nexus) | Shipped on main |
| 7. Parity | [React hooks](../../packages/loom_js/README.md#follow-a-run-from-a-react-app): `loom-sdk/react` `useRun`/`useRunStream` (and framework-free `watchRun`) follow a run's status, steps, output and stream live in the browser, with short-lived run read tokens that read only their runs (host policy still checked) and configurable CORS (Trigger.dev realtime hooks and public access tokens) | Shipped on main |
| 7. Parity | [Workflows as MCP tools](../../packages/loom_server/README.md#workflows-as-mcp-tools): `POST /v1/mcp` (Streamable HTTP) lists each workflow a credential may submit as a typed tool (definition `description` and `input_schema`, now enforced on every submission), starts runs on call and returns their output or a handle `loom_get_run` waits on; retried requests reach the same run | Shipped on main |
| 7. Parity | [Schedule backfill](../scheduling.md#backfill): run every slot of a past range (interval or timezone cron), paused or not, oldest first and once each, waiting instead of skipping under `overlap: forbid`; every scheduled run reports its slot (`schedule.scheduled_for_unix_ms`) in its projection and envelopes (Temporal schedule backfill) | Shipped on main |
| 7. Parity | [Cross-run cache](../execution-primitives.md#cross-run-cache): read-only and billable steps and journaled calls reuse a result an earlier run in the same scope recorded for the same input (or key paths) within a TTL, with provenance (`cached_from`), per-namespace bounds and clearing; the AI adapters cache model calls by model and parameters. None of Temporal, Hatchet, Inngest or Trigger.dev caches across runs | Shipped on main |
| 6. Autonomy | [Autonomous recovery](design/autonomous-recovery.md): interrupted model calls retried within budget by default, stable idempotency keys per journal entry (R1); reconcile checks and fail-instead-of-suspend escalation (R2) | Shipped on main |

Deliberately excluded: transparent deterministic replay of arbitrary code (it would
contradict the no-replay effect rule), a Loom-operated compute cloud, batch tasks,
middleware and a broad integration catalogue. Claims of leadership also need the
open qualification gates above and one published comparison of the same agent
workflow against Hatchet or Temporal covering worker loss, a lost reply after a
committed effect and revoked authority. A [draft](comparison-draft.md) has the Loom
results and the documented competitor behaviour; the competitor runs are not yet
reproduced.

## Future product work

The current Settings menu exposes General, Appearance, Members & access,
Integrations, Execution & limits, Data & retention, and Change history. Workspace
naming and authorized history are host-backed; appearance is browser-local;
operational sections link to existing management controls. Retention/redaction
remain explicit host configuration.

Potential later additions include notification delivery/preferences, host-backed
security and credential management, workspace descriptions/icons, and configurable
date/time display. Define persistence, scope, authorization and working behavior
before adding controls. These are candidate additions, not shipped capabilities or
an agreed new release deadline. FluxMQ/Propeller and other application integrations
also remain deferred; no application needs them to start using Loom.

## Maintaining this roadmap

Update this page when scope or status changes. Keep detailed acceptance criteria
with a concrete implementation proposal and move that proposal to the archive when
closed. Do not revive old Atomic rollout requirements or historical release
checklists merely because they are retained in the archive.
