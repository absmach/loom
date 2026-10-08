# Bounded bulk retries

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

D5 exposes native/SDK fan-out through the existing verified single-attempt retry
path, plus opt-in dashboard selection, exact attempt preview, confirmation and
durable outcome inspection. Runtime capacity controls and recurring schedules
are implemented under their own contracts; see [D5 qualification](../d5-qualification.md).

## Contract

```elixir
# Snapshots reviewed with continuation.retry eligibility and exact attempt identity.
command = Loom.Workflow.bulk_retry(reviewed_runs, "operator-retry-42", "Verified retry-safe evidence")
{:ok, batch} = Loom.bulk_retry(instance, context, command)
{:ok, current} = Loom.bulk_result(instance, context, "operator-retry-42")
```

The native method is `loom_control:bulk_retry/3`. The version-1 command contains
`command_id`, a nonblank UTF-8 `reason` of at most 4,096 bytes, and 1..20 targets:

```elixir
%{workflow_id: "run", expected_revision: 17, step_id: "draft", attempt_id: "original-attempt"}
```

There can be only one target per workflow in a batch. Different attempts of the
same workflow cannot evade that bound. Targets do not accept replacement inputs,
definitions, adapter versions, receipt proofs, scope selectors or child command
IDs. The SDK builder copies the reviewed continuation retry candidate; it does not
authorize retry or refresh the snapshot. Native checks remain authoritative.

Sorting makes target order irrelevant. The instance/scope/command-ID namespace is
shared with bulk cancellation and bound to the creating actor ID. Changing the
operation, targets, revisions, step/attempt identities or reason under an existing
ID conflicts. Cancellation and retry batches cannot silently replace one another.
A new decision needs a new command ID and freshly reviewed snapshots.

## Admission and authority

`bulk_retry` authorizes the whole canonical batch before binding and before each
pending item. Dispatch calls `loom_control:retry/3` with the target's exact identity
and stable derived child command ID. Existing `retry` policy receives the original
execution envelope and verified certificate. Admission, activation, scheduling and
worker checks retain their current authority boundaries.

Bulk permission does not make an uncertain/failed attempt retry-safe. Each item
must satisfy the existing verified observation, correct latest attempt, revision,
suspended/quiescent workflow, pending-schedule exclusion, compatible registration,
deadline, attempt/step and continuation-limit checks. Dispatch uses normal capacity
and budget admission and preserves the original workflow input and deadline.
An accepted retry retains the original attempt/evidence and creates the next attempt
through the existing retry fence; this API does not add automatic retries.

The human reason is durable batch audit. It is not injected into the unchanged
single-attempt retry command or operation input. The batch's child receipt IDs link
the decision to existing workflow retry events and attempt provenance.

## Results and recovery

`Loom.bulk_result/3` returns `operation: :retry`, the reason, timestamps, target
identities and per-item results. Statuses/counts follow the
[shared bulk contract](bulk-cancellation.md#results-and-explicit-continuation):
accepted, rejected, pending and currently withheld. Batch completion means every
item has an outcome, not that every retry succeeded.

**Accepted means retry admission committed.** It does not prove activation,
dispatch or successful execution. The run may remain suspended after a crash or
failed activation. Receipt replay never reactivates an accepted retry. Inspect the
run and make a new explicit decision if additional work is appropriate.

The manifest commits before any item. The existing retry transaction atomically
stores its receipt, supersession/provenance and workflow transition; the batch
records its outcome afterwards. If the caller dies in this gap, resubmitting the
identical batch recovers that receipt without adding another attempt or replaying
activation. Concurrent callers of the same batch observe progress while one local
caller dispatches. Different batches still use ordinary per-workflow revision and
retry checks. No pending batch runs automatically after host restart, restore,
result reads or reconnect.

The common dispatcher checks a one-second budget between items. A retry call can
exceed it and retains its existing 30-second recovery-service timeout. Host policy
callbacks must return promptly. Unavailable responses/exceptions leave the item
pending and stop that invocation. Resubmit explicitly with the original identity
and payload. Definitive command refusals remain recorded on replay, even if policy
later changes. A refusal describes that request; it does not prove a previous
interrupted request had no effect. Current retry authority is also required to
recover an earlier committed single-item receipt.

`read_bulk` and per-workflow `read` control outcome visibility, with the same
instance/scope/creator binding as cancellation. Root authority revocation stops
further pending items; it does not retract an already admitted retry.

## Stored versions and compatibility

Bulk retries introduced no physical layout change under schema 4. The later
[runtime capacity slice](runtime-capacity.md) advances the instance marker to 5.
Existing cancellation manifests retain internal version 1, their original digest and child IDs; they need no migration. Retry
manifests use internal version 2 with `operation: retry`. New readers/dispatchers
support these two explicit formats and reject unknown versions/operation pairs.
The previous cancellation-only native reader already rejects version 2, avoiding
interpretation as a cancellation during downgrade. Full deployment rollback and
mixed package revisions are not qualified by this format choice.

The dashboard checks the public `operation` before reconstructing commands or
enabling continuation. Retry receipts retain step/attempt fields and dispatch only
through `Loom.bulk_retry/3`. Cancellation-only hosts can inspect authorized retry
receipts but cannot continue them. Unknown operations fail closed. SDK consumers
must likewise branch on `operation`; a receipt is not a generic cancellation command.

The same scoped `bulk_commands` namespace is included in full-node backups. Three
VMs qualify the committed-retry/batch-receipt gap across abrupt reopen and full
backup restore: the run remains conservatively suspended, keeps both attempts,
and exact replay only recovers its receipt. ETS remains ephemeral. Batch retention
is unbounded in total count; no archival, expiry, deletion or legacy import support
is added. The supported owner profile is still one active local owner per instance.

The existing 18 API telemetry series remain unchanged. Per-item retry calls use
the normal retry series; bulk envelopes/result reads add no metric series or
OpenTelemetry integration.

## Dashboard contract

Hosts opt into `:retry` through `bulk_actions/1`, offer the per-run `:retry` hint,
and authorize the whole frozen command with `authorize_action(:bulk_retry, ...)`.
Existing `[:cancel]` integrations do not acquire retry authority. Native bulk and
per-attempt policies remain authoritative.

The Runs list offers a separate **Retry verified attempts** mode. Only suspended
runs whose public continuation reports an eligible retry and whose exact original
attempt is readable can be selected. Unverified uncertainty and pending retry
schedules are excluded. Operators can inspect a run and check its outcome first.
Selection uses server snapshots matching the rendered revision, never browser-supplied
step/attempt identities. Up to 20 selections survive filters and pagination.
Changing operation or workspace, leaving the list, remounting, or losing read/host
authority clears unconfirmed selections.

Preview names each workflow, revision, step and original attempt. Those identities
stay frozen even if a run changes elsewhere; native dispatch rejects stale items
individually. Confirmation requires a nonblank reason, starts one asynchronous
worker, and rechecks session binding and current host authority before dispatch
and in the worker. Inputs, evidence, limits and deadlines remain engine-owned.

Saved `batch` links show typed outcomes and distinguish admission from dispatch
or success. Refresh, reconnect and reload only read receipts. **Continue this
batch** explicitly resubmits unresolved items with the original operation, reason,
revisions and attempt identities. Accepted/rejected items do not need to offer
retry again. Forged browser operation/target fields cannot change the command.
Read revocation clears previews or withholds saved outcomes. Closing a receipt
keeps the durable record; stopping a local worker cannot undo committed commands.

Retry-mode discovery adds at most one snapshot and one attempt read per suspended
row on the 20-row page. Checking a nonempty selection adds at most 20 snapshot and
20 attempt reads per refresh. An open receipt adds a batch read. All use public
APIs; there is no private storage scan or filter-based target expansion. The prior
D4 load measurements do not qualify these additional reads.

## Qualification

Protocol tests cover bounds, duplicate workflows, required exact attempt fields,
invalid revisions/reasons and rejected injected input/proof/filter fields. ETS
and Mnesia tests exercise mixed outcomes, immutable binding, operation conflicts,
unverified/missing attempts, pending schedule exclusion, current root/item/read
permissions, concurrent callers, legacy/future stored formats, and caller loss
between retry commit and batch recording. SDK tests qualify builder/API replay and
retained attempt/deadline behavior. Host LiveView tests cover verified-only
selection, schedule exclusion, mode changes, frozen attempts across filters,
stale partial rejection, current host/native/read authority, asynchronous worker
checks, typed receipt replay, pending continuation and withheld outcomes. Browser
checks exercise two verified attempts, desktop/mobile preview, keyboard confirmation,
reason preservation across refresh and passive reconnect/reload.
Final combined release evidence is recorded in [validation history](../validation.md).
