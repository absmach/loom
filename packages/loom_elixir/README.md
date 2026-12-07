# Loom Elixir SDK

Embed Loom in an Elixir or Phoenix application's supervision tree. The SDK calls
the Erlang engine in the same VM. Your product owns its operations, authorization,
business data and UI; Loom owns workflow scheduling and state.

**Status:** v0.3.1 platform release, with registered local/remote operations,
dependencies, bounded loops, signals and child workflows. Effects are
explicitly classified, recorded before invocation and suspended on ambiguity.
Atomic commits, outcome inspection, external cancellation, durable budgets and
explicit continuation after verified success are implemented. Explicit retry requires
a verified retry-safe certificate and fresh host authority. Explicit delayed retry
schedules and fixed-DAG repair guards with host progress evidence are also supported.
Dynamic repair planning and questions remain later work. The optional LiveView dashboard is available.

For a progressive walkthrough, start with [Embedding Loom](../../docs/embedding.md)
and its runnable tutorial. This page is the detailed contract reference.

## Install

Requires Elixir 1.17+ and Erlang/OTP 27+ (`json` is part of OTP). This slice was
validated with Elixir 1.20.2 / OTP 29; a minimum-version CI matrix is still pending.
No model CLI, C compiler or coding runtime is needed for the SDK. PostgreSQL
driver dependencies are resolved by Mix; the SDK itself is not published to Hex.

From a local Loom checkout, add this dependency to your product's `mix.exs`:

```elixir
{:loom_elixir, path: "../loom/packages/loom_elixir"}
```

For this release, use a tagged Git dependency:

```elixir
{:loom_elixir,
 git: "https://github.com/absmach/loom.git",
 tag: "v0.3.1",
 subdir: "packages/loom_elixir"}
```

Alternatively, use `ref:` with an exact commit. Commit your host's `mix.lock`.
The dependency chain is `loom_elixir → loom_core → loom_store`, with shared
`loom_trace` support and PostgreSQL drivers supplied by `epgsql` and `pooler`.
The Loom source projects come from the same checkout.
The engine applications have their own Mix entry points; the root Rebar build
is not used by Mix consumers. Copying only this SDK directory
is insufficient; its native dependencies live in `apps/` in the checkout.

Mix's [`:subdir` option](https://mix.hexdocs.pm/Mix.Tasks.Deps.html)
selects the SDK project while retaining the full checkout for those dependencies.
Use that option for Git consumption. Separate Hex packages have not been published.

## Supervise an instance

Add an instance to your application's children:

```elixir
entry = %{module: MyProduct.Draft, options: %{}, effect: :read_only}

children = [
  {Loom,
   id: "my-product",
   name: MyProduct.Loom,
   storage: {:postgres, pool},
   authorization: %{module: MyProduct.LoomPolicy, options: %{}},
   operations: %{{"draft", "1"} => entry}}
]

Supervisor.start_link(children, strategy: :one_for_one)
```

`id` is a persistent binary storage namespace. `name` is an optional OTP name;
local atoms, `{:global, term}` and `{:via, Registry, {registry, key}}` are supported.
Client methods accept the name or returned PID. Distinct instances need distinct
IDs, and each namespace has one active owner. A stable name follows supervisor
restarts; a PID refers to that particular instance lifetime.

Start a migrated PostgreSQL pool before supervising the instance:

```elixir
# Maintenance only, using separately configured migration credentials:
{:ok, %{schema_version: 21}} = Loom.Postgres.migrate(migration_config)
:ok = Loom.Postgres.grant_runtime(migration_config, "loom_runtime")

# Runtime: the host owns pool lifetime and starts it before its instances.
{:ok, pool} = Loom.Postgres.start_pool(:product_loom_pool, runtime_config)
children = [{Loom, id: "product", storage: {:postgres, pool}, authorization: policy}]
```

Configuration requires `host`, `database`, `username` and `password` (binary or
zero-arity callback), with verified TLS by default. See the [PostgreSQL profile](../../examples/postgres/README.md)
for bounded pool/timeouts and the loopback-only plaintext test option. Startup
checks the schema and never migrates it. Stop all instances before calling
`Loom.Postgres.stop_pool(pool)`.

PostgreSQL instances use a **temporary** child specification: database ownership
loss shuts down the instance and its local work without automatically reacquiring
a lock. The host must deliberately start the child again; interrupted work suspends
for inspection. Do not override this with a permanent restart policy. This cannot
undo external work already dispatched. Use the PostgreSQL effects/outbox helpers for host receipt boundaries; arbitrary
external effects do not become atomic with workflow transitions.

Public calls return `code: :unavailable` on operational store/lifecycle failures.
Control API operational errors and process exits/timeouts also return
`durability: :unknown`, since a command may already have committed before a later
sync/read fails. This conservative marker does not assert that a write happened.
Query failures return ordinary `:unavailable`; a directly observed lost COMMIT
reply always carries the unknown marker.
An unavailable/timeout response can have committed: retain the exact command ID
and payload and inspect/replay its existing receipt after recovery. Never create
a fresh command identity merely because an acknowledgement was lost.

[PG-3 qualification](../../docs/archive/pg3-qualification.md) records engine/SDK
coverage. The [PostgreSQL transition](../../docs/archive/design/postgresql-transition.md)
is complete for its recorded scope; existing legacy data still requires explicit
offline migration.

Storage must be explicit: use `storage: {:postgres, pool}` for durable workflows
or `storage: :ets` for ephemeral tests. Migrate the database and grant the runtime
role before starting the pool and instance. Loading the SDK starts no instance and
resets no store. Mnesia and its runtime backends are no longer packaged; legacy
selection is rejected. Recover old data through the offline migration tools below.

## Implement operations and policy

```elixir
defmodule MyProduct.Draft do
  @behaviour Loom.Operation

  @impl true
  def execute(envelope, _options) do
    title = envelope.input["workflow"]["title"]
    Loom.Operation.result(envelope, :completed, %{"draft" => title})
  end
end
```

`envelope.input` contains `"workflow"` submission input, `"step"` input, and
`"dependencies"` keyed by logical step IDs. Results are correlated to the exact
operation; native code checks identity, bounds, deadline and current authority.
Use binary keys for JSON objects and `:null` for JSON null. Module names/options
come from trusted instance configuration, never submitted workflow data.

Implement `Loom.Authorization.authorize/4` in your host policy module. It receives
an action, trusted context, resource and configured policy options, and returns
`:allow` or `:deny`. Resolve current permissions and verify approval receipts in
your product. The callback must return promptly and must not synchronously call
back into the same workflow owner. Missing policy, errors and all other return
values deny access. Read, execute and complete authority are rechecked each time.
See the [historical native policy contract](../../docs/archive/design/embedded-contracts-v1.md#implemented-native-apis)
for exact action/resource shapes.

## Effectful operations

Register `:billable`, `:idempotent_mutation` or `:uncertain_mutation` for operations
that may charge or change external state. The engine flushes the exact attempt
intention to PostgreSQL before starting its worker. For effects, `:complete` authorization
receives the envelope with an additional `:result` field. Verify its evidence/receipt
against the exact operation and current host authority; a receipt string alone does
not prove anything. Read-only completion retains its original envelope-only shape.

An exception, invalid result, deadline expiry or revoked completion after invocation
is uncertain for effects. Cancellation during an effect suspends the workflow;
uncertainty overrides a requested cancelled/failed outcome. Recovery suspends
unfinished runs without replay. There are no automatic retries, and
`:idempotent_mutation` does not enable replay by itself. PostgreSQL commits lifecycle
state/events/command receipts transactionally and synchronizes its local log before
acknowledgement. ETS is ephemeral. Neither profile guarantees exactly-once external
effects; the host owns its effect/receipt boundary.

A host operation may implement optional `inspect/2` to look up existing evidence
using the original envelope, without resubmitting or cancelling work. Request it with:

```elixir
command = Loom.Workflow.reconciliation(snapshot, "draft", attempt_id, "check-123")
{:ok, _request_receipt} = Loom.reconcile(MyProduct.Loom, context, command)
{:ok, evidence} = Loom.attempt(MyProduct.Loom, context, snapshot.workflow_id, "draft", attempt_id)
# evidence.reconciliation reports checking/checked/failed/interrupted and the outcome.
```

Only an uncertain attempt qualifies, in a suspended run or one that ended (there
the outcome settles the attempt alone and releases its outstanding-operation slot;
the run stays as it ended). The host must authorize
`:reconcile` and verify the correlated result through `:reconcile_complete`, which
receives the original envelope with `:result` added. Final/safely-retryable observations
require a host receipt. Checks run asynchronously in supervised jobs (five seconds,
eight concurrent per instance, 32 per attempt). An accepted request never resumes the
run. Identical replay does not invoke the inspector twice. Restart interrupts pending
checks; a fresh command ID and revision are required for a new check. See the
[historical outcome inspection contract](../../docs/archive/design/effect-reconciliation.md).

External cancellation is a separate explicit action:

```elixir
command = Loom.Workflow.effect_cancellation(snapshot, "draft", attempt_id, "stop-123")
{:ok, _request_receipt} = Loom.cancel_effect(MyProduct.Loom, context, command)
```

The adapter must have advertised optional `cancel/3` when the attempt was dispatched.
It receives the original envelope, `%{command_id: "stop-123"}` and adapter options.
The host grants `:cancel_effect` separately and verifies receipts through
`:cancel_effect_complete`. A cancelled result must prove that the host fenced future
effect acceptance; a stop request alone is insufficient. Completion may have won
and should be returned truthfully. One cancellation is accepted per attempt; replay
never sends it again, including after restart or timeout. Use inspection for a lost
response. Both actions share the 32-action limit and leave the workflow suspended.
Attempt evidence retains `cancellation_requested_at_unix_ms` independently of later
observations. This does not track external resource cleanup or provide durable host
fence/receipt storage by itself. Hosts using PostgreSQL for the mutation can opt into
the helper below.

## Remote submission adapters

Opt in per registered operation with `dispatch: :submit`; synchronous `execute/2`
remains the default. Implement `Loom.Operation.submit/2` and use the original
operation identity as the host's idempotency key. Confirmed results, including
`:running`, need `remote_ref` and a host-verifiable `receipt_ref`:

```elixir
Loom.Operation.result(envelope, :running, %{"state" => "accepted"},
  remote_ref: remote_work_id, receipt_ref: verified_receipt_id)
```

The engine requires `:execute` and `:submit_operation`, then verifies the response
through `:submit_complete`. The callback runs for at most five seconds or the original
deadline, whichever is sooner. A running acknowledgement suspends the workflow for
explicit outcome inspection; it does not automatically poll, resubmit or resume.
Timeout and local job cancellation leave remote effects uncertain.

Verified work references persist privately and reach `inspect/2` / `cancel/3` as
`options.loom_remote_ref`. If the response was lost, look up the original operation
identity. A different returned reference is rejected. Reference IDs must be opaque,
not credentials. Attempt `submission` evidence exposes confirmation status and reference
availability only. Local worker slots do not account for remote capacity or cost.
See [historical remote submission](../../docs/archive/design/remote-submission.md) for the
contract and the deterministic fixture's qualification boundary.

## Offline legacy migration

Legacy Mnesia sources must be exported with the separately pinned
[offline exporter](../../tools/legacy_mnesia_export/README.md), then staged,
projected, verified and explicitly activated using the
[PostgreSQL importer](../../tools/postgres_import/README.md). Preserve source
identity, receipt authority and host evidence. Current runtime packages contain
no live `Loom.Import` API and never open a legacy directory.

## Durable host effects

`Loom.Effects` stores admissions, receipts and cancellation fences in PostgreSQL.
Use a migrated pool and a stable namespace. Host business tables need explicit DDL.

```elixir
{:ok, effects} = Loom.Effects.open({:postgres, pool, "host-effects"}, 4096)
{:ok, _accepted} = Loom.Effects.accept(effects, envelope)
{:ok, result} = Loom.Effects.complete(effects, envelope, fn tx ->
  {:ok, 1} = Loom.Effects.query(tx,
    "INSERT INTO host_documents(operation_id, content) VALUES ($1, $2)",
    [envelope.operation_id, "saved"])
  %{"document" => "saved"}
end)
{:ok, ^result} = Loom.Effects.inspect(effects, envelope)
{:ok, ^result} = Loom.Effects.cancel(effects, envelope)
```

The one-argument callback runs once per call in the receipt transaction. Use only
trusted transactional SQL through its context; network, file and process effects
cannot share that atomic boundary. Invalid output and callback errors roll back.
An uncertain commit requires receipt inspection before retrying. `fence/2` can
persist a cancellation tombstone before acceptance; missing evidence or a failed
fence never proves cancellation. Completed work retains its original receipt.
The namespace limit must match on reopen; receipts are never evicted.

## Durable sender dispatch

`Loom.Outbox` persists delivery/cancellation intent for a host-owned receiver that
deduplicates the exact operation identity and fences its mutations. The host starts a PostgreSQL pool, supplies authenticated transport and supervises dispatch calls.

```elixir
{:ok, outbox} = Loom.Outbox.open({:postgres, pool, "host-outbox"}, %{limit: 4096, max_attempts: 8})
{:ok, queued} = Loom.Outbox.enqueue(outbox, envelope, "receiver-v1")
{:ok, snapshot} = Loom.Outbox.dispatch(outbox, envelope, %{
  authorize: &MyHost.current_delivery_authority/3,
  deliver: &MyHost.receiver_request/3,
  verify: &MyHost.verify_receiver_evidence/4
})
# Persist cancellation intent; the receiver must still confirm the actual outcome.
{:ok, _requested} = Loom.Outbox.request_cancel(outbox, envelope)
```

Callbacks receive action (`:deliver`, `:inspect` or `:fence`), destination and the
original envelope; verification also receives the result. Authorization returns
`:ok`, transport returns `{:ok, result}`, and verification returns `true` only for
authentic evidence. Authority is checked before transport and after verification.
All callbacks are bounded and run outside database transactions. Only verified
completed/cancelled receiver results settle an entry.

`pending/2` finds bounded due work; the host owns polling. Lost replies and dispatcher
death preserve uncertainty and consumed attempts. A queued snapshot is not a remote
receipt. Destination aliases must remain pinned to the same receiver ledger. This
helper supports only qualified `:idempotent_mutation` operations and does not change
workflow state or atomically enqueue an unrelated host mutation. See the
[historical sender contract](../../docs/archive/design/durable-outbox.md) for bounds, races and
restart qualification.

## Submit and inspect

```elixir
context = %{
  schema_version: 1,
  scope: %{application: "my-product", tenant: "tenant-123", resource: "document-456"},
  actor: %{id: "user-789", authority_ref: "host-authority-reference"}
}

workflow =
  Loom.Workflow.new("draft",
    definition_version: "1",
    policy_version: "1",
    limits: %{max_steps: 2, max_attempts: 1, max_duration_ms: 60_000,
              max_output_bytes: 4096, max_cost_microunits: 0})
  |> Loom.Workflow.operation("draft", "draft", "1")
  |> Loom.Workflow.gate("accept", "host-acceptance-v1", dependencies: ["draft"])

command = Loom.Workflow.submission(workflow, "submit-123", "host-run-123", %{"title" => "Hello"})
{:ok, %{workflow_id: id}} = Loom.submit(MyProduct.Loom, context, command)
{:ok, snapshot} = Loom.get(MyProduct.Loom, context, id)
```

Construct context from authenticated host state. The policy must validate the
shown authority reference; it is not a built-in grant. Reusing a submission command
ID with identical content returns the same workflow; different content conflicts.

| Control API | Events and Query API |
| --- | --- |
| `Loom.submit(instance, context, command)` | `Loom.get(instance, context, workflow_id)` |
| `Loom.decide_gate(instance, context, command)` | `Loom.list(instance, context, after_id: "", limit: 50)` |
| `Loom.cancel(instance, context, command)` | `Loom.events(instance, context, workflow_id, after_sequence: 0, limit: 100)` |

`Loom.events/4` accepts optional `types: ["workflow_gate_decided"]` (1–16 event type
strings). Filtering precedes pagination; cursors remain workflow sequences and the
same retention/read-authority rules apply. Omission returns all types. Gate steps
in `Loom.get/3` expose a stable `gate_id` in every status, allowing exact correlation
with retained approval decisions without deriving identity from step names or status.
An expired decision event cannot be reconstructed from the current gate snapshot.

`Loom.attempt(instance, context, workflow_id, step_id, attempt_id)` reads the exact
attempt's persisted input, output, timing and captured log tail with fresh read
authorization. Attempt IDs come from the snapshot step's `attempts`; snapshots show
the latest five, with `attempt_count` for the total. Inputs/outputs exceeding 16 KiB
are omitted with a digest. Logs are capped at the last 16 KiB; `log_truncated`,
byte counts, `log_text_available` and `log_redaction: :unknown` describe their
limits. `input_available`/`output_available` distinguish missing evidence from a
captured JSON `null`. This query adds no live output capture or stream retention;
hosts must supply safe values before storage. Authority references and operation
completion receipts are excluded from the projection.

When a snapshot contains a waiting gate, build a decision from that exact snapshot:

```elixir
{:ok, decision} = Loom.Workflow.decision(snapshot, "accept", "decision-123", :approve, host_receipt_ref)
{:ok, receipt} = Loom.decide_gate(MyProduct.Loom, context, decision)
```

The builder binds revision, gate, candidate, evidence and policy version. Builders that
check the snapshot and can refuse, such as `decision/5`, return `{:ok, command}` or
`{:error, reason}`; pure builders (`submission/4`, `cancellation/3`, `resumption/2`,
`reconciliation/4`, `retry/4`) return the command map directly. Your host
must obtain the receipt for that exact approval. A stale decision returns an error;
refresh the snapshot and re-evaluate authorization before deciding again.
`Loom.Workflow.cancellation(snapshot, command_id, reason)` similarly retains the
expected revision. Native command errors remain structured versioned maps.

## Bulk cancellation

Freeze the exact snapshots reviewed by the operator, including their revisions:

```elixir
command = Loom.Workflow.bulk_cancellation(reviewed_runs, "bulk-stop-42", "Stop this selection")
{:ok, batch} = Loom.bulk_cancel(instance, context, command)
{:ok, current} = Loom.bulk_result(instance, context, "bulk-stop-42")
```

A batch accepts 1..20 distinct runs. Its command ID binds the full target set,
revisions and reason to the current scope and creator. Reordering is harmless;
changing the decision conflicts. Each item uses normal cancellation authority and
revision checks, so changed runs are rejected instead of silently refreshed.
Batch authority is `:bulk_cancel`; receipt queries require `:read_bulk`, and
unreadable workflow outcomes are withheld. Host policies must opt into these actions.

Inspect per-item results: `:accepted` is cancellation acceptance, `:rejected` is a
definitive refusal, and `:pending` requires explicit identical resubmission.
`:complete` means every item has an outcome; it does not prove external effects
stopped. Preserve the original command after a timeout or disconnect: its derived
per-run receipts prevent duplicate transitions. No background process resumes
pending batches. The dashboard optionally exposes selection, confirmation and
receipt inspection through this contract. See the
[historical bulk contract](../../docs/archive/design/bulk-cancellation.md) for recovery,
retention, execution-budget and authorization details.

## Runtime local worker capacity

```elixir
{:ok, current} = Loom.capacity(instance, context)
command = Loom.Capacity.change(current, "maintenance-42", 0, "Drain local workers")
{:ok, receipt} = Loom.set_capacity(instance, context, command)
{:ok, receipt} = Loom.capacity_result(instance, context, "maintenance-42")
```

`max_workers` accepts 0..1024. Zero pauses new starts; active work drains without
cancellation. Raising the limit starts eligible queued work. Fetch a fresh snapshot
and use a new command ID to change it again. Exact replay returns the original
receipt without reverting a newer limit. A timeout may already have committed.

The host must grant instance-wide `:manage_capacity` with resource
`%{instance_id: id, command: exact_command}`; this affects all tenants/scopes in the
instance. `:observe_capacity` permits current state and the creator's scoped receipt
reads. Ordinary workflow permission does not grant administration.

PostgreSQL persists the ceiling and receipts across restart/restore using store schema
5. Boot `capacity.max_workers` seeds revision zero once; later boot changes do not
override stored settings. ETS is ephemeral after full instance loss. Outstanding
reservations, deadlines, budgets, remote work and suspended workflow recovery keep
their existing semantics. The dashboard currently observes the limit; edit controls
are a separate next slice. See the [historical capacity contract](../../docs/archive/design/runtime-capacity.md).

## Bulk retries

Use reviewed snapshots with verified retry-safe continuation candidates:

```elixir
command = Loom.Workflow.bulk_retry(reviewed_runs, "bulk-retry-42", "Verified retry-safe evidence")
{:ok, batch} = Loom.bulk_retry(instance, context, command)
{:ok, current} = Loom.bulk_result(instance, context, "bulk-retry-42")
```

Each of 1..20 distinct runs binds its revision, step and original attempt. The
native engine still enforces verified retry-safe evidence, current `:bulk_retry`
and per-item `:retry` authority, schedule ownership, limits and compatible
registrations. Inputs, deadlines and original evidence are preserved. The reason
is stored in the batch audit, not passed as a new operation input.

Receipts have `operation: :retry`; inspect it before offering operation-specific
controls. Batch IDs share cancellation's scoped namespace, so an ID cannot be
reused for a different operation. Exact replay recovers outcomes without repeating
accepted admissions. `:accepted` does not prove dispatch or success; a restarted
run may remain suspended. Pending items require explicit identical resubmission.
The dashboard supports opt-in retry selection, exact preview and typed receipts. See the
[historical bulk retry contract](../../docs/archive/design/bulk-retry.md).

## Subscribe with bounded delivery

```elixir
{:ok, subscription} = Loom.subscribe(MyProduct.Loom, context, id, after_sequence: saved_cursor)

receive do
  {:loom_events, ^subscription, events, cursor} ->
    process_events(events)
    :ok = Loom.Subscription.ack(subscription, cursor)
end
```

A subscription is linked to its caller and monitors its subscriber. It reads
through the authorized Events and Query API, and holds at most one unacknowledged
page. Only the subscriber can acknowledge the exact delivered cursor. Processing
and acknowledging batches allows the next authorized read. The default poll
interval is 250 ms; no polling occurs while acknowledgment is pending.

On failure it sends `{:loom_subscription_error, pid, error}` and stops normally.
Reconnect with fresh context and your last processed cursor. Deduplicate by
workflow ID and event sequence when replaying a page. Cursor persistence belongs
to the consumer; these subscriptions are not a durable message broker. Event/state
writes commit atomically. Already delivered
content cannot be retracted after permission revocation.

Opt in to `event_history_limit: 1000` (1..10,000) to retain that many versioned
events per new workflow. The limit is persisted per workflow; changing startup
configuration does not prune older workflows. Omission retains unlimited history.
Snapshots and event pages expose `event_history` with the retained cursor bounds.
`cursor_expired` and `cursor_ahead` errors include `oldest_cursor` and `latest_cursor`;
a subscription reports the error and stops. Read a fresh snapshot and subscribe
from its revision, or query from `oldest_cursor` to inspect retained events.
Command receipts/audit evidence and accounting records remain retained after events
expire. See [event history](../../docs/archive/design/event-history.md) for recovery,
backup cursor assumptions and storage bounds.

For host supervision, `Loom.Subscription.child_spec/1` requires an explicit
`:subscriber` PID and uses temporary restart semantics. This lets a view own its
subscription while the host chooses when and under which authority to reconnect.

## Execution activity

Enable activity by supplying `activity: %{module: MyRedactor, options: %{}}` in the
instance options. `MyRedactor` implements `Loom.Activity.redact/2`; it receives a
complete record and must return `{:ok, safe_record}` or `:drop`. Dropped records
become content-free notices. Exceptions and invalid returns deny capture. The host
must sanitize text **and metadata**, and exclude private model reasoning. This is
an explicit host policy boundary, not a built-in universal secret detector.

Inside an operation's `execute/2`, the engine injects a callback in the options:

```elixir
Loom.Activity.emit(options, %{
  schema_version: 1, kind: :log, level: :info,
  text: "Validation started", metadata: %{"tool" => "test-runner"}
})
```

Only the owning worker can invoke this callback, during its active execution.
Every append rechecks native `:activity_append` authority with the exact operation
envelope. Grant this action separately in host policies. A synchronous append is
acknowledged after the redacted history is written and synced; no producer mailbox
or detached background logger is created. A record permits `:log`/`:event`, levels
`:debug`/`:info`/`:warning`/`:error`, up to 2048 UTF-8 text bytes and optional JSON
metadata, with a 4096-byte encoded record limit. The last **64 records** per attempt
are retained; further capture is rejected after **1024 accepted records**. Producers
must handle errors such as `:forbidden`, `:redaction_failed`, `:invalid_activity`
and `:capture_limit_reached`. Retention is by record count, not wall-clock age;
completed-attempt cleanup remains host lifecycle work. Total storage across an
unbounded number of workflows is not bounded by these per-attempt limits.

Hosts may use the dashboard's optional [historical execution metadata convention](../../docs/archive/design/model-activity.md)
for agent/model/tool events and individual reported token counts. These stay
host-owned JSON and pass through the same redactor. Activity retention is not a
durable usage ledger; missing usage stays unknown and reports never settle charges.

For explicitly instrumented calls, `Loom.Span` records complete snapshots with
stable IDs and parent relationships in reserved `metadata["loom_span"]`:

```elixir
{:ok, model} = Loom.Span.start(options, :model, "Draft response")
{:ok, tool} = Loom.Span.start(options, :tool, "Search documents", parent: model)
# Run the instrumented work; report the observed outcome explicitly.
{:ok, _} = Loom.Span.finish(options, tool)
{:ok, _} = Loom.Span.finish(options, model)

{:ok, page} = Loom.spans(instance, context, workflow_id, step_id, attempt_id)
```

Handle capture failures according to your host policy; these reports do not change
engine outcomes or settle charges. The owning worker must emit them while active.
The host redactor must approve the complete snapshot; removing it returns
`:span_withheld`. Up to 64 spans and eight parent levels are retained independently
of rolling logs, within the shared 1024-activity-record capture budget. Parents
must already exist in the same attempt. Only running-to-terminal updates and
identical snapshot replays are accepted; conflicting identities/outcomes fail.
Missing finishes remain unknown. Raw reports distinguish `producer_unix_ms` from
`adapter_observed_unix_ms`; observed intervals include event buffering/delivery.
`Loom.spans/6` uses fresh scope/read authorization;
`after_sequence` pages insertion ordinals, so refresh from zero to see updated
endpoints. See the [historical explicit span contract](../../docs/archive/design/attempt-spans.md).

For counters that must survive the rolling window, use `Loom.Measurements.report/2`
during the local operation and `Loom.measurements/5` to inspect all retained attempts
of a workflow. `Loom.attempt/5` includes the retained report. This optional
[historical absolute measurement contract](../../docs/archive/design/attempt-measurements.md)
requires `:report_measurements` authority; repeated identical reports are idempotent
and contradictory reports make coverage unknown. Reports remain unverified and do
not affect budget settlement. Late reporting and corrections are not supported yet.

```elixir
{:ok, page} = Loom.activity(instance, context, workflow_id, step_id, attempt_id,
  after_sequence: 0, limit: 64)

{:ok, sub} = Loom.subscribe_activity(instance, context, workflow_id, step_id, attempt_id,
  after_sequence: last_processed_cursor, limit: 32)
receive do
  {:loom_activity, ^sub, page} ->
    # Process entries, including page.gap/cursor_ahead; deduplicate by attempt/sequence.
    :ok = Loom.ActivitySubscription.ack(sub, page.next_cursor)
end
```

Queries bind workflow, logical step and attempt, and recheck `:read` authority.
Pages report first/last sequence, retention gaps, a cursor ahead of history,
capture limits and whether capture is configured. The subscription permits one
unacknowledged page; even its first empty page carries capture metadata. Reconnect
from a processed cursor with fresh authority. An evicted range is reported rather
than silently presented as complete. Activity is stored independently of workflow
revisions and snapshots; it does not advance the workflow event cursor.

Process adapters can use `Loom.Activity.LineBuffer` to frame byte chunks into
complete lines before redaction. It bounds partial lines to 2048 bytes by default and withholds
an entire overlong/invalid line instead of leaking separately redacted fragments.
This cannot detect secrets deliberately spread across separate logical records;
the host must choose an appropriate policy. Callback errors stop further delivery
and are available in `buffer.error`. Structured adapters can set `max_line_bytes:`
in `LineBuffer.new/2`, up to 65536, to parse bounded provider envelopes before
selecting public fields. This does not increase native record limits. Never emit
raw provider payloads as activity; only an explicit public-field allowlist may
reach the host redactor and storage.

## Run the consumer fixture

The [embedded host](../../examples/embedded_host) starts two instances, executes
draft → review → approval, cancels the other run, and consumes scoped events.
Its policy is explicitly a fixture policy. Product integration must supply real
authorization and receipt handling.

```sh
cd examples/embedded_host
mix test
# Configure and explicitly migrate PostgreSQL as described in the host README.
mix run -e ':ok = EmbeddedHost.run()'
MIX_ENV=prod mix release
```

`Loom.Testing.fixture/0` loads the same definition used by Erlang tests.
`Loom.Testing.await_status/5` provides bounded test polling. These helpers install
no policy. For the SDK's own tests, run `mix test` in `packages/loom_elixir`.

From the repository root, `python3 scripts/check_postgres_embedded.py --output
/tmp/loom-embedded-postgres-check` provisions disposable databases and tests fresh
path and commit-pinned Git consumers. It removes the original source snapshot,
builds the fetched consumer's release, and checks two normal boots plus abrupt
halt/recovery at approval gates. Original submission receipts and both isolated
namespaces survive; Mnesia is absent and coding applications are absent.
The [host README](../../examples/embedded_host/README.md) documents runtime
configuration and explicit migration. The package checker is invoked by the PostgreSQL runner with its disposable databases. These checks
need local Mix/Git tooling and Hex cache/network; the PostgreSQL wrapper also
requires the database fixture toolchain.

## Optional dashboard

Phoenix hosts can mount [Loom Dashboard](../loom_dashboard/README.md) over the same
instance and authorization context. It supplies Runs and Run detail through this
SDK, with packaged styles and small graph hooks. See the
[runnable dashboard host](../../examples/dashboard_host/README.md).

## Coding application

Coding belongs to [Loom Code](../loom_code/README.md), not an engine profile. Generic
instances reject `profile: :coding`. SDK dependencies contain no repository, agent,
review, merge or coding-context modules. Existing native workflows keep the same
public API. Legacy data requires the explicit offline migration procedure. See
[ADR 0005](../../docs/archive/decisions/0005-loom-code-application.md).

### Outstanding operation capacity

Set `capacity: %{max_workers: 4, max_outstanding: 20}` on the instance to bound
outstanding attempts independently of local worker slots. `max_outstanding` defaults
to `:infinity`; zero closes new operation admission. Queued and unresolved dispatched
attempts hold capacity across PostgreSQL restart. At the limit, the new attempt is denied
before dispatch and its step fails (or, with `admission_policy: :suspend`, its run
suspends); no automatic retry is performed. With `when_full: :wait` it waits instead: the
step stays `ready` with no attempt, shows `waiting_for_capacity: %{since_unix_ms, reason}`,
and is admitted once there is room, those of higher priority and of older runs first. This
covers `remote.max_outstanding` too, which a run that another run waits for may then
exceed, up to 1,024, so that callers cannot block the runs they wait for. The
[durable server](../../docs/durable-server.md) waits. Confirmed terminal
settlement releases capacity. Retry-safe but unresolved attempts retain their slot.

Attempt summaries and `Loom.attempt/5` expose `capacity.status` (`:held`, `:released`,
`:denied`), `reason` and `limit_at_admission` (integer or `:null`). Changing the host's
startup ceiling affects new admissions. This is operation accounting; unknown usage
and provider costs remain unknown. See the [historical capacity contract](../../docs/archive/design/operation-capacity.md)
for restart, legacy records, scope and current scan-based admission limits.

### Durable operation budgets

Opt in with instance `budget_microunits: 1_000_000` and an explicit
`reserve_microunits` on each operation registration. Admission also enforces the
workflow's `limits.max_cost_microunits`. Values are nonnegative integers; the host
owns their denomination. Omission leaves budgeting disabled.

Return final `usage_microunits` using `Loom.Operation.result/4`, with a receipt.
The separate `:settle_usage` policy must verify its final total. Verified usage replaces
the reservation once; unknown usage keeps it reserved and overruns count in full.
`Loom.reconcile/3` can also check missing usage for a terminal attempt without changing
its accepted result or rerunning work. Attempt `budget` evidence distinguishes unknown
from verified zero and exposes no receipts. See the [historical budget contract](../../docs/archive/design/operation-budgets.md)
for examples, legacy-history admission denial, restart and current limitations.

For an already verified charge, use `Loom.Workflow.usage_correction(snapshot, step_id,
attempt_id, command_id, new_total, receipt_ref, reason)` and pass its validated command
to `Loom.correct_usage/3`. The new amount is an absolute total. The host's separate
`:correct_usage` policy must verify the receipt against the complete command,
original operation envelope and original settlement. Corrections preserve those
originals and append bounded audit history. Unknown reservations stay held. Exact
replay rechecks current authority and returns the same receipt without adjusting
twice. Budget projections expose original/effective usage and correction count.

## Explicit continuation

After outcome inspection verifies every dispatched operation completed, a suspended
workflow may continue its never-dispatched steps:

```elixir
{:ok, snapshot} = Loom.get(instance, context, workflow_id)
command = Loom.Workflow.resumption(snapshot, "resume-command-id")
Loom.resume(instance, context, command)
```

The host must authorize `:resume`. Completed outputs/approvals, original deadline,
cumulative attempts and budget charges are preserved. `snapshot.continuation` explains
eligibility and remaining limits. Unknown/failed/cancelled dispatched work cannot be
resumed. Restart requires another explicit command; old receipt replay starts no work.
Hosts must retain compatible versioned registrations; older runs without the initial
registration pin cannot resume. See [historical workflow continuation](../../docs/archive/design/workflow-continuation.md).

## Synchronous requests to a running step

A journaled step can serve requests while it runs: it waits in code and answers.

```elixir
# inside the step
{:ok, %{"question" => q}} = Loom.Journal.wait(options, "q1", "question", 600_000)
:ok = Loom.Journal.respond(options, "q1", %{"answer" => answer(q)})

# a caller
{:ok, %{response: %{"answer" => a}}} = Loom.send_request(instance, context, %{
  request_id: "chat-42", workflow_id: run, step_id: "assistant", name: "question",
  value: %{"question" => "What changed?"}, timeout_ms: 30_000})
```

The request is delivered as that wait's signal, so the step resumes on a new attempt
and answers with `respond/3`; the caller gets the response in the same call. The
request is recorded before delivery, so retrying a `request_id` (after a lost reply
or a timeout) returns the same response instead of delivering again; the same ID with
a different value is `idempotency_conflict`. A step that is not waiting for `name`
yet, because it is in a model call, sleeping or waiting for something else, gets the
request queued: requests queue in arrival order, up to 32 per step
(`request_queue_full`), and each is delivered at the step's next wait for `name` while
its caller keeps waiting. A queued value the wait's schema refuses is answered with
`signal_schema_mismatch`, and a step or run that finishes before delivery returns
`request_not_accepted`. A passed `timeout_ms` (1..60_000) returns `request_timeout`
while the request stays delivered or queued; a run that finishes without answering a
delivered request returns `workflow_finished_without_response`. Over HTTP this is
`POST /v1/runs/:run/requests`; Python callers use `Client.send_request` and steps
`ctx.respond`.

## Event triggers

```elixir
gold = Loom.EventTrigger.filter(["customer", "tier"], "gold")
{:ok, _} = Loom.create_event_trigger(instance, context,
  Loom.EventTrigger.create(welcome_definition, "gold-welcome", "create-gold-welcome",
    "order.paid", filter: [gold], input: %{"gift" => true}, reason: "Welcome gold customers"))

{:ok, %{runs: runs}} = Loom.publish_event(instance, context,
  %{event_id: "stripe-evt_123", type: "order.paid", payload: payload})
```

Every enabled trigger in the scope whose `event_type` equals the event's `type` and
whose filters all match the payload starts one run. Filters use the shared
[conditions](../../docs/execution-primitives.md#conditions): `equals`, `in`, `gte`,
`exists`, `contains`, `starts_with` and the rest, for example
`Loom.EventTrigger.filter(["total"], 500, op: :gte)`. Its input is
`%{"event" => %{"id", "type", "payload"}, "trigger_id" => id, "params" => input}`.
Run identities derive from the event and trigger IDs, so publishing the same
`event_id` again (for example a redelivered webhook) returns the same runs; the same
ID with a different payload is reported as `idempotency_conflict`. Runs start as the
trigger's owner under fresh `submit` authority, like scheduled occurrences; the
publisher needs `:publish_event`. Paused definitions hold or reject the runs as for
any submission. A scope holds at most 128 triggers, an event matches at most 32, and
payloads are at most 64 KiB. `Loom.set_event_trigger/3` enables or disables a
trigger at its revision; `Loom.event_triggers/2` and `Loom.event_trigger/3` read
them. A host's webhook endpoint verifies the sender and calls `publish_event/3`.

A trigger with `batch: %{max_size: 50, timeout_ms: 10_000, key: ["account"]}`
collects matching events instead and starts one run per batch, when it holds
`max_size` events or `timeout_ms` after its first event, separately for each value
at the `key` path. The run's input is `%{"events" => [...], "trigger_id", "params",
"batch" => %{"key", "size"}}`, and publishing reports `status: :batched` until the
event's batch starts a run. A batch holds at most 256 KiB of events. The trigger
remembers every event it took for at least 7 days, however many follow: publishing
one again in that time adds nothing and replies with `duplicate: true`, `:batched`
while its batch is open, then the run the batch started (or why it was rejected).
The same event ID with a different payload is `idempotency_conflict`. After the
window the ID is new to the trigger again.

A long agent or chat session can outgrow one run's journal (256 entries, 64 pauses,
1 MiB of results per step) or deadline. `Loom.Journal.continue_as_new(options, input)`
starts a run of the same definition with fresh input, deadline and journal, in the
same scope with the same owner and priority, and completes the current step with
`%{"continued_as" => workflow_id}`; the successor's projection shows `continued_from`.
Carry forward only what the next run needs (a summary, not the whole history). The
successor's identity derives from the run, step and key, so a lost reply never starts
two; it is admitted under current submit authority like any submission.

Events also reach running workflows. A journaled step can wait in code for the next
matching event in its scope, and a definition can cancel its runs when one arrives:

```elixir
case Loom.Journal.wait_for_event(options, "paid", "payment.completed",
       [%{path: ["order"], equals: order_id}], 86_400_000) do
  {:ok, %{"payload" => payment}} -> ...
  :timeout -> ...
end

Loom.Workflow.new("onboarding", ...,
  cancel_on: [%{event_type: "user.deleted", match: [%{event: ["user_id"], input: ["user_id"]}]}])
```

The wait ends the attempt like `wait/4` and resumes the step with the event
(`%{"id", "type", "payload"}`) or `:timeout`. `cancel_on` (at most 8) cancels a run
when an event's payload paths equal the given paths of the run's input and its
optional `filter` [conditions](../../docs/execution-primitives.md#conditions) match
the payload. Only events
published after the wait or run was recorded count, and each event acts on a run at
most once. An event that arrives while the run is suspended is kept for the step,
which takes it once the run resumes. `publish_event/3` reports the runs it resumed and
cancelled in `resumed` and `cancelled`; delivery acts as the run's own context, under its
current authority. A matching run that could not take the event is in `refused` with a
`code`: `output_limit_exceeded` when the event is larger than the run's
`max_output_bytes`, `forbidden` when its policy denies it. That run goes on waiting for
another event.
A scope holds at most 1,000 waiting watches per event type.

To wait for whichever comes first, an event, a signal, the next message or a
timeout, use `Loom.Journal.wait_any/4`:

```elixir
case Loom.Journal.wait_any(options, "turn", %{
       "reply" => :message,
       "approved" => {:signal, "approved"},
       "paid" => {:event, "payment.completed", [%{path: ["order"], equals: order_id}]}
     }, 600_000) do
  {:ok, "paid", %{"payload" => payment}} -> ...
  {:ok, name, value} -> ...
  :timeout -> ...
end
```

See [waiting for the first of several things](../../docs/execution-primitives.md#waiting-for-the-first-of-several-things).

## Run output streams

Any embedded operation can append progress, partial results or model tokens to its
run's durable stream with `Loom.Stream.emit(options, "tokens", %{"text" => chunk})`.
Applications read it with `Loom.stream(instance, context, workflow_id, after: n,
wait_ms: 20_000)`, `GET /v1/runs/:run/stream`, the
[JavaScript client](../loom_js/README.md) or the Python client's `follow`. Entries
have a per-run `sequence`, so a reader resumes exactly after the last one it saw and
nothing emitted before it connected is lost. With `wait_ms`, an empty page waits for
new entries (long polling). `complete` is true once the run finished and every entry
was read; the run's own output remains its result. Only the step's live running
attempt can append. A run holds at most 20,000 entries and about 32 MiB, and each
entry's data is at most 16 KiB, so batch tokens (for example every 100 ms). Streams
need schema 17 and are archived with their run.

## Journaled operations: reuse work after a lost worker

Register an operation with `journaled: true` and wrap each model call, tool call or
other effect in `Loom.Journal.step/5`:

```elixir
operations: %{{"agent.research", "1"} =>
  %{module: MyApp.Research, options: %{}, effect: :billable, journaled: true}}

def execute(envelope, options) do
  {:ok, plan} = Loom.Journal.step(options, "plan", :billable, envelope.input, fn ->
    {:ok, MyLLM.plan(envelope.input)} end)
  ...
end
```

Each entry's intent commits before the effect and its result after it. Entries belong
to the step, so a later attempt gets recorded results back without running `fun`
again. If the worker is lost (a crash, an exception or an expired remote lease) and
every open entry is `:read_only` or `:idempotent_mutation`, the engine records the
attempt as `failed` with `retry.reason: :worker_lost` and starts the next attempt
immediately, within `limits.max_attempts`. By default an open `:billable` entry (an
interrupted model call) is taken over and run again by that attempt, which needs
budget admission like any other; register `recovery: %{billable: :suspend}` to
suspend instead. An open `:uncertain_mutation` entry is never run again on its own:
the next attempt gets it back and `Loom.Journal.step/6` asks its `reconcile:`
function whether the effect happened (`{:completed, result}`, `{:failed, result}`,
`:not_started` to run the call now, or anything else when it cannot tell). If
nothing can tell, the call is recorded as uncertain and `step` returns
`{:error, %{"reason" => "outcome_unknown", "idempotency_key" => key}}` now and on
every later attempt, so the code (or the model) decides: check, ask the user, or
call again under a new key. Register `recovery: %{on_unresolved: :suspend}` (for
payments and other effects a person must settle) to suspend the run instead,
`%{on_unresolved: :fail}` to fail the step, or `%{uncertain: :suspend}` to suspend
as soon as the worker is lost. A `fun` of one
argument receives `%{idempotency_key: key}`, the same on every attempt, for APIs that
deduplicate; with it, declare the call `:idempotent_mutation`. See
[autonomous recovery](../../docs/internal/design/autonomous-recovery.md). Reusing a key with a
different effect or input returns `journal_divergence`. Bounds: 256 entries, 64 KiB
per input/result and 1 MiB of results per step. `journaled: true` is the host's
attestation that every external effect of the operation goes through the journal.
`Loom.journal(instance, context, workflow_id, step_id)` lists entries with their
status, owning attempt and reuse count; the dashboard shows them as **Calls**.
Journals are archived with their run and need schema 16 or later.

Journaled code can also pause without holding a worker:

```elixir
:ok = Loom.Journal.sleep(options, "cool-down", 60_000)
case Loom.Journal.wait(options, "approval", "approved", 86_400_000) do
  {:ok, decision} -> ...
  :timeout -> ...
end
```

The first call records the pause and ends the attempt as `:yielded`, freeing its
worker and capacity slot. The step shows `:sleeping` or `:waiting_signal` with a
`yield` (kind, key, deadline, signal name). When the sleep is due, the signal arrives
(`Loom.signal/3` with this step ID and signal name) or the wait times out, a new
attempt replays the journal to the pause and the call returns. Deadlines are durable
and clamped to the workflow deadline. Yields do not count toward `max_attempts` or
`max_steps`; a step may yield at most 64 times. Code before a pause should be
journaled, because it runs again on the resuming attempt.

To ask a person, `Loom.Journal.ask/4` waits the same way for an answer given with
`Loom.answer/3` (or the dashboard's **Answer question**), checked against an
optional answer schema; the run's `questions` lists it meanwhile
([asking a person from agent code](../../docs/execution-primitives.md#asking-a-person-from-agent-code)):

```elixir
case Loom.Journal.ask(options, "refund", %{"amount" => 120},
       answer_schema: %{"type" => "object", "required" => ["approved"]}) do
  {:ok, %{"approved" => true}} -> ...
  {:ok, _} -> ...
  :timeout -> ...
end
```

A journaled step can start child runs at runtime from definitions it declares:

```elixir
Loom.Workflow.operation(wf, "research", "agent.research", "1",
  spawn: %{max_children: 8, definitions: [%{name: "summarize", definition: summarize}]})

# inside execute/2
for {doc, n} <- Enum.with_index(docs), do:
  {:ok, _} = Loom.Journal.spawn(options, "doc/#{n}", "summarize", %{"doc" => doc})
{:ok, results} = Loom.Journal.join(options, "all", Enum.map(0..(length(docs) - 1), &"doc/#{&1}"))
```

Code can only name a declared definition (`spawn_not_declared` otherwise), never
submit a graph. Each spawn key maps to one deterministic child, so a later attempt
gets the same child back. Children inherit the parent's scope, deadline and budget
tree, nest at most 8 deep and are bounded by `max_children` per step
(`spawn_limit_reached`). `join/3` returns each child's `status`, `workflow_id` and
leaf `output` (null when it does not fit the 64 KiB entry); if any child is still
running it yields, the step waits as `:waiting_children` without a worker, and a new
attempt resumes once all have finished. A failed child is reported, not raised.
Cancelling the parent cancels its active runtime children. `spawn` needs a
`journaled: true` registration (`spawn_requires_journal`).

## Workflow notifications

```elixir
{Loom, id: "documents", storage: {:postgres, pool}, operations: ops, authorization: policy,
 notification: %{types: [:run_failed, :run_suspended, :approval_needed, :budget_blocked],
                 adapter: MyApp.Notifier, adapter_options: %{channel: "#ops"}}}
```

Types are `:run_failed`, `:run_suspended`, `:run_completed`, `:run_cancelled`,
`:run_rejected`, `:approval_needed` (one per gate that starts waiting) and
`:budget_blocked` (an admission denied by budget). A notification is stored in the
same commit as its workflow transition and then delivered at least once by the
instance's delivery owner through `MyApp.Notifier.notify/2` (a `Loom.Notifier`).
The package holds identity, status and step id only, never inputs, outputs or
receipts. Errors, crashes and timeouts retry with exponential backoff up to
`max_attempts`; delivery never changes workflow state. Without `types`, nothing
is recorded. See `Loom.Notifier` for the package fields and bounds.

### Built-in alert channels

`Loom.Alerts` is a ready-made adapter that sends notifications to Slack,
PagerDuty, signed webhooks and email, routed by type, definition name and run tags:

```elixir
notification:
  Loom.Alerts.notification(
    types: [:run_failed, :run_suspended, :approval_needed, :run_completed],
    dashboard_url: "https://ops.example.com/loom",
    channels: %{
      "oncall" => %{kind: :pagerduty, routing_key: System.fetch_env!("PD_ROUTING_KEY")},
      "team" => %{kind: :slack, webhook_url: System.fetch_env!("SLACK_WEBHOOK_URL")},
      "audit" => %{kind: :webhook, url: "https://audit.example.com/loom", secret: "whsec_..."},
      "mail" => %{kind: :email, to: ["ops@example.com"], deliver: {MyApp.Mailer, :deliver_alert}}
    },
    routes: [
      %{types: [:run_failed, :run_suspended], names: ["billing-*"], channels: ["oncall", "team"]},
      %{types: [:approval_needed], tags: ["customer:acme"], channels: ["team", "mail"]},
      %{channels: ["audit"]}
    ]
  )
```

- **Routes:** a route matches on `types` (default all), `names` (exact or a
  `prefix*`, default all) and `tags` (any of them, default any); each channel of
  every matching route receives the notification once. Without `routes`, every
  channel gets every type.
- **Messages:** a title such as "Run failed: billing-report (invoice-42)", the
  failing or waiting step, the definition, tags and a link to `dashboard_url`;
  never inputs, outputs or receipts.
- **PagerDuty** (Events v2) opens an incident keyed by the run for failed or
  suspended runs (severity error), approvals and budget blocks (warning), and
  resolves it when a completion, cancellation or rejection of that run is routed
  to the same channel.
- **Build rollbacks:** `:build_rolled_back` reports a worker build ramp that
  rolled itself back ("Worker build v43 rolled back: 6 of 20 ramped runs failed"),
  naming the run that tipped it. PagerDuty opens it as an incident of its own,
  keyed by the build and the rollback, not by that run. See
  [gradual rollout](../../docs/worker-versioning.md#rolling-out-a-build-gradually).
- **Webhooks** are signed as [Standard Webhooks](https://www.standardwebhooks.com)
  (`webhook-id` is the notification ID), so receivers verify them with any
  Standard Webhooks library and deduplicate on the ID.
- **Email** goes through your mailer: `deliver` is called with
  `%{to:, subject:, text:}` and returns `:ok` or `{:error, reason}`.
- **Delivery:** channels are sent in parallel within `timeout_ms` (default 5 s).
  If one fails, the notification is retried and the channels that already have
  it are skipped (on the same node; after a restart one may repeat). Failures
  are logged with the channel and reason only. URLs must be HTTPS.
- Configuration is checked when the instance starts: an unknown channel in a
  route, a non-HTTPS URL or a malformed secret fails at boot.

## Sleeps, wait timeouts and conditions

`Loom.Workflow.sleep/4` adds a durable pause, `Loom.Workflow.wait/6` accepts
`on_timeout: :continue`, and `run_if: Loom.Workflow.run_if(step, path, value)`
(with `op:` for any [condition](../../docs/execution-primitives.md#conditions), such
as `op: :gte`) makes any operation, gate, wait, sleep, child or map step
conditional on a direct dependency's output. Unmet conditions produce `:skipped`
steps that dependents treat as settled with `:null` output. Snapshots project
`run_if`, `on_timeout`, `duration_ms` and `sleep_deadline_unix_ms`. See
[wait timeouts, sleeps and conditional steps](../../docs/execution-primitives.md#wait-timeouts-sleeps-and-conditional-steps).

## Automatic retry with backoff

Declare a retry policy on an operation step whose registration is `:read_only` or
`:idempotent_mutation`, or `:billable` with host consent (below):

```elixir
Loom.Workflow.operation(workflow, "fetch", "docs.fetch", "1",
  retry: %{max_attempts: 4, initial_delay_ms: 500, backoff_factor: 2, max_delay_ms: 10_000})
```

Only a correlated `:failed` result triggers it. The step enters `:retry_waiting`
and, after `initial_delay_ms * backoff_factor^(N-1)` (capped by `max_delay_ms`),
returns to `:ready` for a new admission. Defaults are 1,000 ms, factor 2 and
60,000 ms. `max_attempts` includes the first attempt, must be 2–100 and cannot
exceed `limits.max_attempts`. Each new attempt has its own ID, generation and
reservation and rechecks capacity, budget, step limits and current authority.
A retry that cannot start before the workflow deadline is not scheduled.

Return `Loom.Operation.result(envelope, :failed, output, retryable: false)` to make a
failure final. Add `retry_after_ms: n` (0–86,400,000), for example from a provider's
`Retry-After` header, to wait at least that long; it can exceed `max_delay_ms` but
the retry must still start before the workflow deadline. Uncertain, cancelled,
denied and limit outcomes never retry automatically; they keep the explicit
inspection contracts below.

Billable operations, such as model calls, retry only when the host registers them
with `automatic_retry: true`:

```elixir
operations: %{{"llm.answer", "1"} =>
  %{module: MyApp.Answer, options: %{}, effect: :billable, reserve_microunits: 50_000,
    automatic_retry: true}}
```

Only the host can attest that a failed provider call is safe to repeat. Each billable
retry also requires the failed attempt's cost to be settled: an admitted budget
reservation (`budget_microunits` and `reserve_microunits` configured) and verified
usage, with no unsettled or overflowing stable calls. Report the actual usage on the
failure, usually `usage_microunits: 0` for a rejected rate-limited call; unknown usage
leaves the failure final so retries cannot stack unknown charges. Every retry reserves
its own budget, so an exhausted budget stops retrying through normal admission.
`automatic_retry` is rejected on `:uncertain_mutation` registrations, and changing it
makes runs that recorded the earlier registration incompatible for explicit continuation.

Submission rejects `retry` with `retry_effect_not_permitted` on `:uncertain_mutation`
registrations and on `:billable` ones without host consent, and rejects it on steps
that declare `repair`. The authoring catalogue reports each operation's
`automatic_retry` eligibility.

Each scheduled retry appends `operation_retry_scheduled` with `attempt`,
`next_attempt`, `delay_ms` and `not_before_unix_ms`. The replaced attempt stays
`:failed` and projects `retry: %{status: :automatic_retry, next_attempt: ..,
max_attempts: .., delay_ms: .., not_before_unix_ms: ..}`. Cancelling the workflow
during backoff stops the step without another attempt. Restart follows the normal
recovery mode: with opt-in reattachment the persisted not-before time is re-armed;
otherwise the run suspends for explicit continuation like any unfinished step, and
replaced failures do not block it.

## Explicit retry

```elixir
{:ok, snapshot} = Loom.get(instance, context, workflow_id)
command = Loom.Workflow.retry(snapshot, step_id, attempt_id, "retry-command-id")
Loom.retry(instance, context, command)
```

Only a host-verified `safely_retryable` inspection of the exact latest dispatched
attempt qualifies. The host separately authorizes `:retry` against the original
envelope, `result` certificate, `command` and `definition`. Executors receive an
optional private `retry_of` proof and must verify the original fence at their effect
boundary. Unknown/failed/cancelled status alone never grants retry.

The original attempt is retained as `:superseded`; the new attempt gets its own ID,
generation and reservation. Prior charges, unknown usage, attempt limits and the
original deadline remain in force. One retry target is supported per command; other
unresolved dispatched work blocks acceptance. This command creates no retry schedule.
See [historical explicit retry](../../docs/archive/design/explicit-retry.md).


## Delayed retry

```elixir
command = Loom.Workflow.schedule_retry(snapshot, step_id, attempt_id,
  "schedule-command", System.system_time(:millisecond) + 60_000)
Loom.schedule_retry(instance, context, command)

{:ok, pending} = Loom.get(instance, context, workflow_id)
Loom.cancel_retry(instance, context, Loom.Workflow.cancel_retry(pending, "cancel-schedule"))
```

One explicitly authorized pending schedule per workflow survives PostgreSQL restart.
Both `:schedule_retry` and `:retry` authority, current retry-safe evidence, contract
and original limits are checked when due and through invocation. A fresh attempt
needs its own reservation. The due time is an absolute not-before bound, strictly
before the original deadline; polling and admission can delay execution.

Cancellation needs separate `:cancel_retry` authority and wins only before activation.
A consumed schedule interrupted by restart needs fresh recovery; receipt replay
never reactivates it. Inspect `snapshot.continuation.retry_schedule` for its status,
time, reason and lifetime count (maximum 32). See [historical delayed retry](../../docs/archive/design/delayed-retry.md)
for clock, discovery and backup/restore boundaries.


## Bounded repairs

Declare an operation with a direct evidence dependency and a shared serial group:

```elixir
Loom.Workflow.operation(workflow, "repair-1", "draft.repair", "1",
  dependencies: ["review-1"],
  repair: %{group_id: "draft", evidence_step: "review-1",
    max_repairs: 3, max_no_progress: 1})
```

The completed source result supplies `progress` fingerprints and a `:repair` or
`:satisfied` decision, plus a receipt verified by fresh host `:repair` authorization.
Loom counts persisted admissions, blocks repeated candidates/unchanged progress and
preserves those bounds through retries/restart. Satisfied steps carry the exact
source output forward without invoking an executor or reserving new cost; approval
gates remain. See [historical repair progress](../../docs/archive/design/repair-progress.md)
for the evidence schema, ordering, authority resource and conservative failure rules.

## Creation-cohort aggregates

`Loom.aggregate(instance, context, created_from_unix_ms: from, created_before_unix_ms: before)`
returns status totals and terminal-duration coverage over the half-open creation
interval. Optional `search`/`status` filters match `Loom.list/3`. Both APIs enforce
current `:list` and per-workflow `:read` authority. `Loom.list/3` accepts the same
optional pair of bounds and includes `aggregate` across all matching pages,
independent of `after_id` and `limit`. Missing durations remain unknown.

See the [historical contract, consistency boundaries and measured costs](../../docs/archive/design/workflow-aggregates.md).
Collection reads use the transactional creation index with a candidate `scan_limit`
of at most 10,000 (also the default), before search/status/read filtering. Oversized
ranges return `:query_limit_exceeded`. `Loom.list/3` supports `order: :created_desc`
and `cursor: page.next_cursor`; changing cursor scope/range/filters returns
`:invalid_cursor`. Original `after_id` ordering remains the default SDK behavior.

The PostgreSQL runtime requires schema 21. Apply migrations and runtime grants
explicitly before startup; opening an instance does not migrate or create a backup.
Back up the entire engine schema, host tables and external evidence together.
See [Configuration](../../docs/configuration.md#durable-storage) and
[Operations](../../docs/operations.md#first-deployment-and-upgrades). Historical
Mnesia index names and automatic opening-time upgrades do not apply to this runtime.

## Execution cohort observations

Add `include_execution: true` to `Loom.list/3` or `Loom.aggregate/3` to include
operation/version step states and local active/queued counts across all readable
matching workflows. List responses place this in `aggregate.execution`; aggregate
responses place it in `execution`. Counts follow the same scope, range and filters.
The optional projection has a separate status, 10,000-step/256-operation-version/
256-KiB bounds, and separately timestamped local observations. Timeout returns
unknown counts rather than stale or zero values. The host must allow
`:observe_capacity` with resource `%{instance_id: id}` to disclose the shared worker
limit. This permission grants no additional workflow access.

The local counts describe worker leases; remote health remains unknown.
`execution.outstanding_reservations` separately reports durable held/released/denied
attempt counts and its own timestamp. `attempt_scan_limit` (1..10,000, default
10,000) bounds readable matching attempts including settled/retried history.
Overflow gives that subprojection `:query_limit_exceeded` without partial counts.
The shared outstanding-operation ceiling uses the same `:observe_capacity`
authority, with explicit finite/unlimited/hidden states. See the
[original reservation design](../../docs/archive/design/reservation-observability.md).
Hidden/out-of-range work can use the shared pool; visible counts cannot establish
free capacity. See the [historical contract](../../docs/archive/design/execution-observability.md).

## Finish-time observations

```elixir
{:ok, history} = Loom.history(instance, context,
  from_unix_ms: from, before_unix_ms: before, bucket_ms: 3_600_000)
```

This separate half-open finish interval includes runs created earlier. `summary`
and up to 120 `buckets` report current completed/failed/rejected/cancelled counts,
normalized finishes/hour, failed share and known/unknown duration coverage with
nearest-rank p50/p95. Duration includes waiting since initial creation. Empty
samples and reversed/missing timestamps stay unknown. Retry/continuation can change
previous buckets: this is current retained state, not an immutable event ledger.

Optional `search`, `status` and `scan_limit` retain list/read authority. The scan
bound (default/max 10,000) includes terminal candidates with missing finish timestamps
from all time in that scope/status, before search/read filtering. Such readable
matching records appear in `unplaced_terminal_count`, make `complete` false and are
excluded from interval totals. Overflow returns an error without partial counts.
See the [original finish-time design](../../docs/archive/design/finish-time-observability.md).

## Host-reported executor inventory

Configure `executor_inventory: %{module: MyHost.Inventory, options: %{},
stale_after_ms: 30_000}` and implement `Loom.ExecutorInventory.snapshot/2`.
`Loom.executors(instance, context)` reads the exact authorized scope independently
of workflow ranges/filters. Hosts explicitly grant `:observe_executors` for the
collection and `:observe_executor` per row. These permissions cover shared reported
executor metrics and are separate from local `:observe_capacity` authority.

Reports contain up to 128 rows / 64 KiB, with ID/name/scope, reported health and
optional observation time/activity/concurrency. The engine rejects invalid or
duplicate reports, bounds the callback, removes foreign/denied rows, and marks
stale/future/missing observations with unknown current health/capacity. Unknown
counts remain `:null`; a failed query does not reuse an old healthy report.
A successful empty result means no visible reported entries, not an empty physical
fleet. Providers own trusted collection, identities, clocks, caching and probe limits.
This API neither dispatches work nor changes reservations. No storage upgrade is
introduced. See the [historical contract](../../docs/archive/design/executor-inventory.md).

## Creation-cohort usage

`Loom.list/3` and `Loom.aggregate/3` accept `include_usage: true`. The dashboard's
Runs page displays this **Usage** panel automatically. Effective verified charges
include accounting corrections and all retained attempts, including failures and
superseded retries. Reservations stay separate; a total remains unknown until every
stored attempt has accounted usage or was released/denied before dispatch.
The workflow creation range selects the cohort; these are current charges, not
spending during that interval. Existing list/read permissions apply, and bounded
refusals preserve run totals. See the [historical usage contract](../../docs/archive/design/usage-observability.md)
for coverage, integer limits, recovery and measurements.

## API telemetry and Prometheus

Enable `telemetry: true` on an instance to collect bounded in-memory API counters
and latency histograms. `Loom.telemetry(instance, context)` requires separate native
`:observe_telemetry` authority for `%{instance_id: id}`; this is instance-wide data
across every scope, not an own-tenant workflow view. Counters reset on instance
supervisor restart and are not restored with durable workflows.

`Loom.Telemetry.prometheus(instance, context)` rechecks authority and returns
`{:ok, text}` or an error with no samples. Use `Loom.Telemetry.content_type/0` for
the host's scrape response. The SDK starts no exporter or HTTP endpoint; the host
owns scrape authentication, transport and target labels. See the
[historical telemetry contract](../../docs/archive/design/api-telemetry.md) for fixed labels,
reply-versus-workflow semantics, excluded observations, overflow and measurements.


`Loom.Telemetry.workflow_prometheus(instance, context, window_ms: 86_400_000)`
renders **scoped** workflow gauges from authorized `aggregate/3` and `attention/3`
reads: `loom_runs{status}` for runs created in the window,
`loom_run_terminal_duration_seconds{stat}`, `loom_operation_steps{operation,
operation_version,status}`, `loom_local_workers{state}` and
`loom_attention_issues{kind}`. Unlike API telemetry it uses ordinary list/read
authority and includes host operation names; errors return no partial samples.

## Pause one workflow definition

```elixir
{:ok, current} = Loom.definition_pause(instance, context, "invoice-review")
{:ok, _receipt} = Loom.set_definition_pause(instance, context, %{command_id: "pause-42",
  name: "invoice-review", expected_revision: current.revision, paused: true,
  reason: "Provider incident"})
```

By default (`mode: :hold`) new top-level submissions and scheduled occurrences of
that name in the caller's scope are stored as `:held` runs in a bounded FIFO backlog
(`max_held`, default 1,000) without starting anything. Resuming releases them in
arrival order at `release_per_second` (default 10) through normal capacity and budget
admission, so a backlog cannot stampede the instance; new submissions join the tail
until it drains. Each released run's deadline starts at release, `max_hold_ms`
cancels runs that waited too long (`workflow_hold_expired`), and held runs can be
cancelled. `mode: :reject` returns `definition_paused` instead. Runs already
admitted, and children of running parents, are never held. Authorization is checked
first, so the pause is not revealed to callers who cannot submit.

## Flow control: concurrency keys, throttling, debounce and priority

```elixir
definition =
  Loom.Workflow.new("summarize", definition_version: "1", policy_version: "1", limits: limits,
    flow: Loom.Workflow.flow(["user_id"], max_running: 2, rate: %{limit: 30, period_ms: 60_000}))
  |> Loom.Workflow.operation("summarize", "llm.summarize", "1")

Loom.submit(instance, context,
  Loom.Workflow.submission(definition, "cmd-1", "run-1", %{"user_id" => "u7"}, priority: :high))
```

`flow` groups runs of one definition, in one scope, by the value at `key` (a path
into the workflow input; runs without it share the `nil` group). Per key:

| Option | Effect |
| --- | --- |
| `max_running: n` (1–1,000) | At most `n` runs are active, cancelling or suspended at once |
| `strategy:` | Over `max_running`: `:queue` (default) waits; `:cancel_newest` rejects with `:flow_limit_reached`; `:cancel_in_progress` cancels the oldest running runs and every queued one, and the new run starts when they stop |
| `rate: %{limit: n, period_ms: ms}` | At most `n` starts in any `period_ms` window |
| `debounce: %{wait_ms: ms, max_wait_ms: ms}` | A run waits `wait_ms`; a newer run with the same key cancels it (reason `superseded`) and waits again, so only the last of a burst runs, with its input. `max_wait_ms` caps the delay of a steady stream |
| `max_queued: n` (1–1,000, default 1,000) | More waiting runs are rejected with `:flow_queue_full` |

A run that cannot start yet is stored with status `:held` and starts automatically,
in `priority` then arrival order, when a run with its key finishes, the rate window
moves or its debounce wait ends. Its deadline starts when it starts. Held runs can be
cancelled. A run is saved before it is counted, under the store's writer lock, so
concurrent submissions never exceed a limit. Child runs, including children spawned
from a journaled step, follow their own definition's flow, so a parent can cap its
fan-out; a definition pause holds runs first, and they join the flow queue on resume.
At most 1,024 keys per instance can have waiting runs at once (`:flow_backlog_full`).

`priority:` (`:low`, `:normal`, `:high`, `:critical`) on a submission also orders
local step capacity and remote work: `discover` lists higher-priority attempts first
within a page, and pools pick them first within the account whose turn it is, so
tenant fair shares still apply.

## Shared rate limits

Flow control limits runs of one definition. A shared rate limiter limits a
resource that every run uses, such as a model provider's requests or tokens per
minute:

```elixir
{Loom, id: "agents", rate_limits: %{
  "llm-rpm" => %{limit: 500, period_ms: 60_000},
  "llm-tpm" => %{limit: 200_000, period_ms: 60_000, partition: :tenant}
}, ...}

# Each attempt of this step takes 1 unit from the user's bucket first.
Loom.Workflow.operation(d, "draft", "llm.draft", "1",
  rate_limits: [%{limiter: "llm-rpm"}, %{limiter: "llm-tpm", key: ["user_id"], units: 2_000}])
```

A step whose buckets are short stays `:ready` (its projection shows
`rate_limited`) and is admitted when they will have refilled. Inside a journaled
operation, take units before each call and settle what it really used:

```elixir
{:ok, _} = Loom.Journal.rate_limit(options, "tpm-1", "llm-tpm", units: estimate, key: user)
{:ok, reply} = Loom.Journal.step(options, "model-1", :billable, fn -> {:ok, MyLLM.call(prompt)} end)
{:ok, _} = Loom.Journal.settle_rate_limit(options, "tpm-1-used", "tpm-1", reply["total_tokens"])
```

A short wait (up to `wait_ms:`, default 10 s) happens in the process; a longer one
ends the attempt like `Loom.Journal.sleep/3`. Grants are journaled, so a replay
never takes units twice. `Loom.rate_limits(instance, context)` reads every limiter
and its busiest buckets, and `Loom.set_rate_limit/3` changes, adds or removes one
at runtime. See [shared rate limits](../../docs/execution-primitives.md#shared-rate-limits).

## Circuit breakers

A circuit breaker stops every run from hammering a dependency that keeps failing:

```elixir
{Loom, id: "agents", circuit_breakers: %{
  "llm" => %{failure_threshold: 5, window_ms: 60_000, open_ms: 30_000, max_open_ms: 600_000}
}, ...}

Loom.Workflow.operation(d, "draft", "llm.draft", "1", circuit_breaker: "llm")

# Inside a journaled operation, guard each call:
{:ok, reply} = Loom.Journal.step(options, "model-1", :billable, :null,
  fn -> {:ok, MyLLM.call(prompt)} end, circuit_breaker: "llm")
```

After `failure_threshold` failures within `window_ms` the breaker opens: steps
wait at dispatch (projection `circuit_open`) and guarded calls wait or pause the
step, spending no attempts or budget, until `open_ms` has passed. Then one probe
goes through; its success closes the breaker, its failure opens it again for twice
as long, up to `max_open_ms`. `Loom.circuit_breakers/2` reads them,
`Loom.set_circuit_breaker/3` forces one open (pausing that dependency everywhere),
closed or back to auto, and the `:circuit_opened` notification type reports an
opening. See [circuit breakers](../../docs/execution-primitives.md#circuit-breakers).

## Sagas

A step that changes the world can declare its undo. If the run ends failed,
cancelled or rejected, one compensation run undoes every completed step and
journaled call that declared one, newest first:

```elixir
Loom.Workflow.operation(d, "charge", "payments.charge", "1",
  compensate: %{operation: "payments.refund", operation_version: "1"})

# Inside a journaled operation, register the undo with the call it undoes:
Loom.Journal.step(options, "charge", :idempotent_mutation, %{"amount" => 5}, fn -> charge() end,
  compensate: %{operation: "payments.refund", operation_version: "1", input: %{"amount" => 5}})
```

The run's summary names its `compensation` run, which reports `compensates`.
Each undo gets the original's input, output and status (an uncertain outcome is
undone too), retries by default when its registration allows, waits (the
compensation run is held for a resume) when outstanding capacity or the budget
denies it, and a rewind of a
compensated run runs the undone steps again. See
[sagas](../../docs/execution-primitives.md#sagas-undo-completed-work).

## Service calls across teams

`Loom.Workflow.service/4` adds a step that runs a workflow another team exposes
through the instance's `services:` option, in that team's scope and under its
authority. The host's `call_service` policy decides who may call what;
`input`/`input_from` choose exactly what input crosses over; the step's output is
the callee's final outputs. See [service calls](../../docs/execution-primitives.md#service-calls-across-teams).

## Cross-run cache

```elixir
# A step whose document was summarized by any run in the last week completes at once.
Loom.Workflow.operation(d, "summarize", "llm.summarize", "1",
  cache: %{ttl_ms: 7 * 86_400_000, key: [["workflow", "document_id"]]})

# Inside a journaled operation: identical prompts reuse the recorded answer.
Loom.Journal.step(options, "model-1", :billable, %{"prompt" => prompt},
  fn -> {:ok, MyLLM.call(prompt)} end, cache: %{ttl_ms: 86_400_000})
```

Only `:read_only` and `:billable` work is cached, per scope. A cached step has
no attempt and shows `cached_from`; `Loom.clear_step_cache/3` empties a
namespace. See [cross-run cache](../../docs/execution-primitives.md#cross-run-cache).

## Run scores

```elixir
{:ok, _} = Loom.Journal.score(options, "self-check", "quality", 0.8, comment: "cited sources")
Loom.score_run(instance, ctx, %{workflow_id: run, score_id: "eval-1", name: "quality", value: 0.4})
Loom.score_summary(instance, ctx, workflow: "support", name: "quality")
```

Scores say how good a run's result was; they aggregate per workflow, worker build
and name, and a build ramp can roll back on them. See [run scores](../../docs/execution-primitives.md#run-scores).

## Durable memory

```elixir
{:ok, %{"value" => profile}} = Loom.Journal.get_memory(options, "profile", "profiles", user_id)
{:ok, _} = Loom.Journal.update_memory(options, "learned", "profiles", user_id, &Map.put(&1 || %{}, "tone", "brief"))
```

Keyed JSON state per scope that outlives runs, read and written once per journal
entry; `put_memory/6` with `expected_revision:` is a compare-and-set whose
mismatch is a result (`"written" => false`). `list_memory/4` lists keys by `prefix:`
with a cursor and `ttl_ms:` lets a key expire. Hosts use `Loom.get_memory/4`,
`Loom.list_memory/4`, `Loom.put_memory/6` and `Loom.delete_memory/5`
(`:read_memory`, `:write_memory`).
See [durable memory](../../docs/execution-primitives.md#durable-memory).

## Runtime outstanding-operation admission

```elixir
{:ok, current} = Loom.outstanding_capacity(instance, context)
command = Loom.Capacity.outstanding_change(current, "close-maintenance", 0, "Drain outstanding work")
{:ok, receipt} = Loom.set_outstanding_capacity(instance, context, command)
{:ok, saved} = Loom.outstanding_capacity_result(instance, context, "close-maintenance")
```

Requires separate `:manage_outstanding_capacity` instance administration; current
state and creating actor/scoped receipt reads require `:observe_capacity`. Limits
are 0..1,000,000; pass `nil` to the builder for unlimited (native/SDK projection
`:null`). Zero refuses new operation admissions, while already admitted queued,
active and remote work retain their reservations. Workflow submission stays open;
a newly ready operation denied by capacity fails under the existing rules.

Fetch a fresh revision before changing the limit again. Reopening does not retry
previous denials. Stored settings override later startup defaults; old command
replay returns its receipt without restoring its limit. Local worker slots and
budgets remain independent. The dashboard reservation panel observes the effective
limit; hosts can separately opt into its dashboard editor with finite/zero/unlimited
previews, required reasons and passive receipt links. See the
[historical admission contract](../../docs/archive/design/runtime-outstanding-capacity.md)
for the original transaction ordering and recovery rationale. Current upgrade and
restore instructions are in [Operations](../../docs/operations.md).


## Admission holds and the attention inbox

To pause for an operator when outstanding capacity or budget denies admission, set
`admission_policy: :suspend` on the workflow definition (or pass it to
`Loom.Workflow.new/2`). Omitted or `:fail` preserves terminal denial.

```elixir
definition = Map.put(definition, :admission_policy, :suspend)
{:ok, page} = Loom.attention(instance, context, kind: :capacity_blocked, limit: 20)
# After reviewing the exact workflow and current limits:
{:ok, run} = Loom.get(instance, context, workflow_id)
{:ok, receipt} = Loom.resume(instance, context,
  Loom.Workflow.resumption(run, "reviewed-admission-resume"))
```

The all-age, authorized inbox supports `:all`, `:approval_needed`, `:outcome_unknown`,
`:recovery_required`, `:cleanup_unconfirmed`, `:capacity_blocked`, and `:budget_blocked`.
Rows carry stable issue IDs, exact step/attempt targets, recorded issue/run ages and
bounded keyset pagination. Counts exclude unauthorized workflows. Query-bound errors
never return partial totals. See the [historical issue contract](../../docs/archive/design/dashboard-attention-inbox.md).

A denied attempt has not dispatched. `run.admission_hold` supplies the recorded hold
and current limit probe; `run.continuation` supplies actual resume eligibility.
Changing limits does not resume a hold. Explicit resume checks current authority,
revision, original limits and all prior outcomes, then performs fresh admission.
Denied attempts never ran and do not count toward `max_attempts` or `max_steps`; a
run can be resumed 32 times. A suspended run may also be cancelled through `Loom.cancel/3` when its
`admission_hold` projection says `cancellable`, including after a service restart.
All attempts must be settled, runtime bindings stopped, and orchestrated child
obligations resolved. Unresolved external effects must first be reconciled.
Workflow budget ceilings remain immutable, and ordinary worker queueing creates no
attention issue. No database migration is required.

## Runtime instance budget administration

```elixir
{:ok, current} = Loom.budget(instance, context)
command = Loom.Budget.change(current, "budget-review", 2_000_000, "Reviewed allowance")
{:ok, receipt} = Loom.set_budget(instance, context, command)
{:ok, saved} = Loom.budget_result(instance, context, "budget-review")
```

Separate `:manage_budget` instance authority permits changes; `:observe_budget`
permits current settings and creating-actor/scoped receipts. Limits are integer
microunits from 0 through 9,007,199,254,740,991. Explicit builder `nil` disables
new accounting admission checks (native/SDK projection `:null`); existing charges
and reservations remain. Zero can still admit free operations when existing charges
and reservations are zero. The host owns the denomination; Loom does not price tokens.

Changes bind an exact revision and reason, persist across PostgreSQL restart and reject
stale previews. Exact replay only returns the historical receipt. Startup defaults
seed the setting once. Lowering preserves existing work and accounting; raising does
not retry denials or resume workflows. Enabling after unaccounted work fails closed.
Switching accounting mode also retains the existing continuation compatibility check.
The dashboard now offers a separately opted-in budget editor with finite/disabled
choices, exact confirmation and passive historical receipts. See the
[historical runtime budget contract](../../docs/archive/design/runtime-budget.md).


## Recurring workflow schedules

UTC cron expressions and fixed intervals have native/SDK creation, pause/resume, manual triggers and
durable occurrence history. Start with a registered workflow and trusted context:

```elixir
create = Loom.Schedule.create(definition, "hourly-report", "create-hourly", %{},
  interval_ms: 3_600_000,
  start_at_unix_ms: System.system_time(:millisecond) + 60_000,
  misfire: :coalesce,
  misfire_grace_ms: 1_000,
  reason: "Reviewed hourly report")
{:ok, _} = Loom.create_schedule(instance, context, create) # paused by default
{:ok, current} = Loom.schedule(instance, context, "hourly-report")
{:ok, _} = Loom.trigger_schedule(instance, context,
  Loom.Schedule.trigger(current, "test-hourly", "One manual check"))
{:ok, history} = Loom.schedule_history(instance, context, "hourly-report")
{:ok, _} = Loom.set_schedule(instance, context,
  Loom.Schedule.change(current, "enable-hourly", true, "Enable reviewed cadence"))
{:ok, page} = Loom.schedules(instance, context, limit: 20)
{:ok, receipt} = Loom.schedule_result(instance, context, "test-hourly")
```

Use `Loom.Schedule.cron(definition, id, command_id, input, "0 */2 * * *", options)`
for a numeric five-field calendar. Set `timezone: "Europe/Paris"` (or another
bundled IANA name); UTC is the default. Pass the same start, misfire, grace and
reason options, without `interval_ms`. Cron supports wildcards, ranges, lists and steps;
Sunday is 0 or 7. Restricted day-of-month and weekday fields use OR, while wildcard
fields use AND. Dates are bounded through 2199 and impossible calendars are rejected.
`Loom.Schedule.next_cron(expression, timestamp_ms, timezone)` previews the next
matching occurrence as a UTC instant, inclusive and rounded up. The two-argument
form uses UTC. See [Scheduling](../../docs/scheduling.md) for DST behavior and
retained timezone rules. Cron grace must be less than 60 seconds; missed
slots coalesce without replaying every minute.

`Loom.Schedule.once(definition, id, command_id, input, run_at_unix_ms, options)`
creates a paused one-off schedule for an absolute UTC instant. Its single occurrence
uses the same durable identity, authority and overlap checks; the schedule then
disables itself, and re-enabling returns `schedule_exhausted`. If the owner claims
it late, `:coalesce` still submits it and `:skip` records a skipped occurrence once
lateness exceeds `misfire_grace_ms`. Projections report `once: true`.

To pause, fetch a fresh snapshot and use `Loom.Schedule.change(current, new_id,
false, reason)`. Pause preserves already claimed occurrences and workflows. Manual
triggers work while paused and do not change the automatic cadence. Replaying the
same command returns its original receipt; reads and receipt replay create no work.

`coalesce` submits only the latest due slot after an outage or pause. `skip` also
discards that latest slot if its lateness exceeds `misfire_grace_ms`. Both record
missed counts and advance the persisted cursor. Grace must be smaller than the
interval. Fixed intervals span 1 second through 365 days and require UTC; they
measure elapsed time rather than a local calendar. Cron supports IANA timezones.
The schedule overlap policy and normal admission, worker, workflow and budget
limits determine whether another occurrence can run. Definitions/input and
timing are immutable; pause and create a new schedule to change them.

Hosts map separate `:manage_schedules`, `:trigger_schedule`, `:run_schedule`,
`:list_schedules` and `:read_schedule` capabilities. Actual submission still requires
`:submit`. Automatic occurrences recheck current authority using the creating actor's
context. Trigger history hides workflow links without normal `:read` permission.
At most 128 schedules per instance are retained in this local profile; history and
receipts have no expiry. See the [historical recurring schedule contract](../../docs/archive/design/recurring-schedules.md)
for original delivery semantics. [Scheduling](../../docs/scheduling.md) owns the
current timezone and schema upgrade contract.

Test from the repository root with `python3 scripts/check_host_recurring_schedule.py`.
It runs deterministic workflows across four disposable VMs and checks both submission
crash windows and full restore without using providers or existing preview stores.


### Late attempt reports and durable identities

Use `Loom.report_attempt(instance, trusted_context, command)` for host/deployer
reporting during or after execution. Supply exact workflow/step/attempt IDs,
`schema_version: 1`, a stable `command_id`, `expected_revision` (initially 0), a
nonblank `reason`, and `measurements` and/or `attribution`. Current `:report_attempt`
authority is required even on replay. Supplied counters replace the absolute
snapshot; they are never added again. `Loom.attempt/5` returns current measurements
and `attempt_report` revision/history. These reports do not settle financial usage.

The contract retains up to 32 audited revisions per attempt, independently of rolling
activity. Attribution accepts generic kind/name/source identities from any deployer.
See the [historical complete command example, lifecycle and testing guide](../../docs/archive/design/attempt-reports.md).
The current PostgreSQL schema 21 is installed through explicit host administration.

### PostgreSQL host effect receipts

`Loom.Effects.open({:postgres, pool, namespace}, limit)` enables PostgreSQL receipts
and cancellation fences. Its `complete/3` callback takes a transaction context:
use `Loom.Effects.query(tx, sql, params)` for host SQL so business writes and the
receipt commit together. Callbacks do not retry automatically. Inspect the original
operation after `{:error, :durability_unknown}`; do not assume the write rolled back.

See the [callback migration example and disposable database test](../../docs/archive/pg4-effects.md).
`Loom.Outbox.open({:postgres, pool,
namespace}, options)` now persists sender claims and attempt bounds in PostgreSQL;
see the [outbox callback contract and recovery tests](../../docs/archive/pg4-outbox.md).
`Loom.Effects.open_receiver/2` and `receiver_identity/1` now pin a durable receiver
ledger identity ([schema-8 upgrade and tests](../../docs/archive/pg4-receiver-identity.md)).
The example hosts and selected preview use PostgreSQL.

### Retained attempt history

`Loom.attempts(instance, context, workflow_id, limit: 40)` discovers retained
attempts beyond `Loom.get/3`'s latest-five tail. Follow `next_cursor` or
`previous_cursor` with the same page size. Rows contain step identity, kind,
status and a minimal attempt/timing projection; unattempted steps have
`attempt: :null`. Read payloads and logs separately with `Loom.attempt/5`.
Gate rows include `approval_wait` with the latest recorded wait's endpoints,
revisions, exit status and duration. Open or reversed intervals have null duration.
`omitted_occurrences` and `earlier_history_unknown` distinguish repeated waits and
legacy coverage. These boundaries survive event pruning.
`step_timings` contains one entry per distinct step represented on the page,
including current step status and its full `retained_attempt_count`. Dependent
steps have `dependency_wait`; gates have `approval_wait`, using the same fields.
These latest step-level intervals are independent of attempts and do not change
row counts or cursor membership. They are available on any page containing that
step. Dependency duration includes readiness processing delay; it is not a
per-attempt or per-predecessor measurement. Root steps have no dependency wait.

Pass `include_waits: true` to page retained dependency and approval occurrences
alongside attempts. Wait rows have `attempt: :null` and a `wait` map with stable
`wait_id`, kind, occurrence, boundaries, outcome and nullable `attempt_id`.
The latter is an explicit admission link, never a timestamp inference.
Rows follow definition order then recorded start time; unknown starts sort first.
Each wait consumes one page row, replacing otherwise empty step placeholders.
`step_timings.wait_coverage` reports retained, total and omitted occurrences by kind.
Retention is capped at 64 occurrences per step/kind and 256 archived occurrences
across the workflow, plus each current wait. Earlier overwritten/expired data is
explicitly unavailable. Timeline cursors bind this mode and wait membership;
new occurrences or eviction require refreshing. Default attempt-only reads remain
compatible, including their latest-wait fields.

The query rechecks scope and current read authority on every page. Retry insertion
or retention changes return `:stale_cursor`; restart with an empty cursor.
`:query_limit_exceeded` means the bounded scan could not establish a complete
retained set. See the [historical paging and clock contract](../../docs/archive/design/dashboard-timing-contract.md#retained-attempt-paging-contract).

Submit an independent child workflow with
`Loom.submit_child(instance, context, submission, %{workflow_id: parent_id,
step_id: step_id, attempt_id: attempt_id})`; optionally include `span_id`. The
parent must be a running attempt in the same scope and instance. Creation and the
immutable relationship commit together. `Loom.child_runs/6` pages up to 64 retained
children per attempt; `Loom.get/3` includes the authorized `parent_run` backlink.
Parent cancellation, retry and costs do not propagate. See
[historical child-run semantics](../../docs/archive/design/child-runs.md).

## Conversation and request sessions

Hosts can attach trusted, immutable correlation when submitting a workflow:

```elixir
command =
  Loom.Workflow.submission(definition, command_id, host_run_id, input)
  |> Map.put(:session, %{namespace: "support.conversation", id: conversation.id})

{:ok, run} = Loom.submit(instance, context, command)
{:ok, catalog} = Loom.sessions(instance, context, limit: 20)
{:ok, members} = Loom.sessions(instance, context, session: command.session, limit: 20)
```

Derive `conversation.id` from an authenticated host record. In addition to `:submit`,
your policy must authorize `:correlate_session` against the full command, on every
submission/replay. Membership is immutable and scoped to the instance plus
application/tenant/resource. It does not grant reads or actions and is not inherited
by children or schedules.

Queries require `:list` and current `:read` on each member before counts/pagination.
Default/max discovery scan is 10,000 scoped workflows; pages contain 1–100 entries.
Use `next_cursor` only while `has_more`; `:stale_cursor` requires an empty-cursor
refresh. Unknown/inaccessible sessions return `:not_found`. No amounts or durations
are summed. See the [historical complete contract](../../docs/archive/design/dashboard-sessions.md).


### Service resource catalogs

`Loom.resources(instance, context)` reads an optional host `service_resources`
provider. `Loom.ServiceResources` documents its bounded, scoped callback schema.
It covers trusted application/environment identity, registered workflow versions
and sandbox mappings to exact readable attempts. `Loom.Workflow.digest(definition)`
returns the content digest used to verify registry-to-run links. Run snapshots now
include `definition_digest`; compact list summaries remain unchanged.

Collection permission is `:observe_resources`; row permissions are
`:observe_service`, `:observe_workflow_definition`, and `:observe_sandbox`. Run and
attempt reads still enforce native scope and current `:read` authority. Provider
failures, invalid reports, stale timestamps and unconfigured catalogs are explicit.
This is a read-only observation API, with no resource creation or cleanup commands.
See the [historical full contract](../../docs/archive/design/dashboard-service-resources.md).


## Cross-run discovery

`Loom.event_feed(instance, context, search: "run-id", type: "workflow_completed")`
returns authorized retained event metadata in newest-first order. `Loom.scheduled_runs/3`
returns delayed-retry projections in due-time order. Both return `entries`, `total`,
`as_of_unix_ms`, `has_more` and `next_cursor`; filters and authority bind the cursor.
Changed evidence returns `:stale_cursor`. The store filters, counts and pages the feed, so
only the returned events are read in full. `:scan_limit` bounds the runs of the scope and
`:event_scan_limit` the event records read in full besides the page; both default to
10,000 and return `:query_limit_exceeded` instead of partial totals.

See [execution primitives](../../docs/execution-primitives.md) for loop/wait/child builders,
usage capture, leases, dynamic worker observations and optional tracing.

Current operation guides: [runtime admission](../../docs/runtime-admission.md),
[storage lifecycle](../../docs/storage-lifecycle.md),
[service operations](../../docs/service-operations.md) and
[coordinator HA](../../docs/high-availability.md). The current runtime requires
PostgreSQL schema **20**; migrations are explicit administration.
