# Remote pools, Airlock and maintenance

Loom supports named remote pools, durable runtime-session bindings, an independent
Airlock worker adapter and schedule overlap prevention. The current runtime requires
PostgreSQL schema **20**. The original Airlock integration was qualified against
`40c3846dcb890d9000343a26162903d4d105ce5f`. Stop old writers before migrating. The
supported coordinator profile remains one active owner per namespace.

## Configure a pool

Register a remote operation with `pool: "generation"`. Applications cannot select
another pool in an untrusted submission. Configure the pool through `Loom.Pools`
or `Loom.Client.Pools` using an operator credential:

```elixir
Loom.Client.Pools.configure(operator, %{
  "pool" => "generation", "command_id" => "initial-generation-pool",
  "expected_revision" => 0, "limit" => 8,
  "application_limit" => 4, "account_limit" => 2,
  "rate_limit" => 60, "window_ms" => 60_000,
  "accounts" => [
    %{"application" => "atomic", "tenant" => "account-a", "weight" => 1},
    %{"application" => "second-app", "tenant" => "account-b", "weight" => 3}
  ]
})

Loom.Client.Pools.get(operator, %{"pool" => "generation"})
```

The native SDK uses atom keys. `manage_pool` and `observe_pool` require explicit
host policy; these are instance-wide controls. Reads expose configuration, revision
and bounded queued/held/retained-session counts to authorized operators. Configuration
receipts bind the command, actor and credential scope. Exact replay returns the old
receipt without restoring old settings. A new command needs the current revision.
Zero pauses new claims; decreasing a limit drains existing grants.

Scope's `application` and `tenant` identify capacity accounts. `resource` does not
create another share. At most 64 accounts are configured in one pool. Concurrency
limits are 0..1024. Admission rate is 1..1,000,000 per account per fixed window of
100 ms..24 hours; adjacent windows can admit twice that amount across their boundary.
Changing accounts does not erase grants held by removed accounts. Within one window,
64 distinct account counters are retained; further churn fails closed until the
window advances.

Saturation returns `pool_waiting` / HTTP 429 from **claim**, leaving the workflow
queued. The supervised worker retries the same claim ID. An absent configuration or
an unconfigured account cannot claim. Existing workflow, budget, deadline and
outstanding-attempt limits still apply. In particular, the separate remote
`max_outstanding` ceiling bounds admission into the queue; it is not a pool slot. A step
beyond it is denied, or waits for room with `capacity: %{when_full: :wait}`.

Smooth weighted round robin credits commit with the winning claim. Eligibility
requires a current authorized claim request within five seconds, an unexpired queued
attempt, a running workflow, and room under all ceilings. This readiness evidence
is only a scheduling hint. An offline worker can delay a competing account until
its readiness expires, but cannot block it indefinitely. Fairness applies to
continuously polling, eligible accounts with compatible workers and comparable
work. It measures admissions, not CPU time or model tokens. Within one account,
attempt IDs provide deterministic ordering among requested candidates. Claim replay
never consumes another grant or admission-rate unit.

At most 1024 active/queued records are hydrated for a pool decision, using the
PostgreSQL partial index. Exceeding that bound refuses further claims rather than
loading unbounded history. Retained sessions count independently of the ordinary
outstanding-attempt ceiling, so operators must reconcile them before accumulating
more than this profile supports. This is a bounded correctness profile; W17 owns
larger-scale throughput and soak qualification.

## Durable runtime bindings

`Loom.Workers` and `Loom.Client.Worker` expose:

| Method | Additional command fields | Meaning |
| --- | --- | --- |
| `runtime_prepare` | `session_id` | Persist a provisioning intent under a live started claim |
| `runtime_bound` | `session_id` | Record that the same session was created |
| `runtime_status` | none | Read binding and current execution lease state |
| `runtime_stopped` | `session_id`, `receipt_ref` | Record host-verified stop evidence, including late cleanup |

All commands include `workflow_id`, `attempt_id`, `claim_id`, use worker-only HTTP
credentials and require their corresponding native action permission. Each session
ID binds to only one attempt within an instance, even after settlement. These IDs
and receipts have no pruning policy yet. A worker cannot replace a binding or
reactivate a stopped session. Historical receipts are not new execution permission.

Host authorization for `runtime_stopped` must verify authoritative evidence for
that exact session and attempt. A successful stop request, worker disappearance,
or expired heartbeat alone is insufficient. Uncertain attempts retain pool grants;
a completed attempt also retains its grant while a bound session is not confirmed
stopped. Usage liabilities remain separate from capacity. An uncertain business
effect still needs ordinary application reconciliation even when its sandbox is gone.

## Independent Airlock package

`packages/loom_airlock` depends on the independent HTTP client. It does not import
engine or store internals. Its development dependency points to the sibling Airlock
checkout; `LOOM_AIRLOCK_PATH` can select the companion checkout. Release packaging
must include both changes. The current Airlock modules require the K8s dependency
at compile time; installing it does not start a cluster or select a provider.

Start Airlock's supervisor and validate the deployment's runtime configuration.
Provide a persistent, exclusive `Loom.Client.Worker.Journal` for sessions, a
separate journal for usage, and a normal `Loom.Client.Worker.Runtime`. Register
`Loom.Airlock.Operation` with options:

```elixir
%{journal: MySessionJournal, handler: MyOperation, evidence: MyRuntimeEvidence}
```

The handler's `prepare(envelope)` returns a session spec, argv and optional import/
export directories, stream options and timeout. `result(envelope, status, output)`
returns the product's verified completion. Output passed to the handler is bounded
to 4096 bytes; full artifacts belong in host-owned artifact storage. The evidence
module's `stopped(session_id)` returns a stable receipt only for observed cleanup.

The adapter derives a deterministic session ID and records intent before creation.
It imports the workspace, streams execution, renews supported provider ownership,
exports artifacts through the runner, saves the result and verifies stop before
returning completion. Worker restart can recover a saved result; it cannot rerun
argv. Provisioning whose outcome cannot be established remains unresolved. In
particular, a missing session after an ambiguous create is not proof that a delayed
create cannot still arrive. Resolving that gap requires provider evidence or a
provider-side creation tombstone; the adapter does not invent one.

Airlock runners differ. Host execution offers no isolation and its stop callback
alone is not adequate evidence. The qualification runner executes only deterministic
fixture commands and independently checks their owned OS process has stopped.
Kubernetes/Firecracker deployment-specific stop, attachment and isolation gates
remain necessary before production rollout; the local fixture suite does not claim
they passed. Configure a server cancellation grace longer than the worker's
five-second heartbeat interval plus cleanup latency; the fixture uses eight seconds.

For long-lived previews, the runtime-binding API retains capacity after operation
completion. A host supervisor must own the preview and eventually attest stop. The
operation adapter itself cleans up its execution session before returning.

## Gateway accounting

The [maintainer reference](internal/execution-accounting.md) explains execution
accounting versus retail billing, session/call lifecycles, policy callbacks,
failure handling and consuming application responsibilities.


Use `Loom.Airlock.GatewayHost` to supply Airlock's host, durable-host and fenced
attempt-authorizer callbacks:

```elixir
defmodule MyGatewayHost do
  use Loom.Airlock.GatewayHost, server: MyLoomGateway
end
```

Configure this module as both `Airlock.ModelGateway` `host:` and `durable_host:`,
and as `Airlock.GatewayToken` `attempt_authorizer:` with `require_fence: true`.
The legacy reserve path intentionally refuses calls if durable accounting was not
configured. The gateway policy can use `Loom.Airlock.Operation.binding/3` to resolve a retained
session claim without copying worker state. It resolves the trusted claim/client binding, checks
entitlements and provider request limits, defines worst-case reservations, and
verifies/converts provider usage into execution units. Pricing remains product-owned.

Airlock allocates the call ID **before** admission. The transient request body lets
policy validate request/output bounds; neither it nor credentials enter the outbox.
The bridge reserves through Loom before forwarding. Reported usage is journaled
before acknowledgement; denied/unavailable capture remains pending and is retried
with the same call ID. A missing provider report retains the reservation. A process
crash before the gateway can persist a report still requires provider reconciliation;
no implementation can infer those tokens from silence. No recovery path sends the
model request again.

**Shared rate limits.** The admission grant may also list
[shared rate limits](execution-primitives.md#shared-rate-limits), so every
sandboxed workload's model calls draw from the instance's buckets:

```elixir
def admission(call) do
  {:ok, %{client: client, identity: claim, max_tokens: 4_000, max_microunits: 2_000,
    rate_limits: [%{limiter: "openai-rpm", units: 1},
                  %{limiter: "openai-tpm", units: 4_000, limit_key: account, settle: :tokens}]}}
end
```

The units are taken in the same commit as the reservation (`reserve_usage` with
`rate_limits`), all or none. When a bucket is short nothing is reserved, the call
is refused before forwarding with status 429 and `retry_after_ms`, and Airlock
sends the workload a `retry-after` header, so its provider client backs off as it
does for the provider itself. `settle: :tokens` corrects a limit by the tokens the
capture reports, once.

A policy can return `request_body` from admission after enforcing provider limits;
the bridge returns it for forwarding but never persists it. Optional
`settled(reservation, capture)` runs only after Loom confirms the exact immutable
capture. Return `:ok` after durably updating the product projection. Failed or
interrupted callbacks retain the outbox; restart/drain repeats capture and that
idempotent callback, never inference. This lets a product release credit only after
both ledgers agree without moving retail pricing into Loom.

Optional `rejected(reservation)` records a definite no-start admission failure.
Only explicit request/authority/conflict rejections invoke it; transport failures
and ambiguous responses retain liability. Callback failures retain a rejection
outbox entry for drain. Host policy must keep a durable single-use call identity
and reserve customer credit before granting admission. In particular, persist a
provider report before requesting capture if the product must recover a crash
between receiving that report and writing the adapter outbox. A missing report
requires evidence-based reconciliation; neither callback fabricates usage.

Each journal is bounded to 128 entries and 16 MiB. Full journals stop new work.
Protect them as application data and use persistent storage with the required
power-loss guarantees. Journals sync files before atomic replacement; they do not
promise filesystem-independent directory durability. The authoritative Loom ledger
continues to retain unknown reservations if a local journal is lost.

## Scheduled maintenance

Register `Loom.Airlock.Maintenance` as an ordinary remote operation and create a
normal durable UTC schedule with `misfire: :coalesce`, `overlap: :forbid`. Supply
its original worker client, session journal, evidence verifier and gateway process.
Maintenance processes at most 16 session entries and 16 usage entries per occurrence.
Durable rotating cursors prevent unresolved entries from starving later ones.
Capture retries are idempotent; session recovery never starts another command.
Finished session records can be removed only after the server has recorded both
completion and stop. Unknown effects stay visible for application reconciliation.

`overlap: forbid` is an optional immutable schedule setting (`buffer_one` and
`cancel_other` instead start the occurrence once the previous run finishes; see
[overlap](scheduling.md#overlap)). Legacy schedules default to `allow`. A manual trigger is refused with `schedule_overlap` while its previous
run is unresolved. Automatic occurrences are recorded as skipped with reason
`overlap`, advancing the cadence without starting another run. Suspended or missing
previous-run evidence blocks overlap. Existing coalesce/skip semantics bound missed
runs, including both sides of a repeated local time. See [timezone scheduling](scheduling.md)
for DST policy and pinned rules.
