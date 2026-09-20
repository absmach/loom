# Bounded bulk cancellation

D5's first slice implements the native/SDK contract. Dashboard selection, preview
and confirmation are next; there are no new bulk controls in the dashboard yet.
Recurring schedules, bulk retries and runtime capacity changes remain separate work.

## Public contract

```elixir
# Fetch and review these exact snapshots before constructing the command.
command = Loom.Workflow.bulk_cancellation(reviewed_runs, "operator-batch-42", "Stop these runs")
{:ok, batch} = Loom.bulk_cancel(instance, context, command)
{:ok, current} = Loom.bulk_result(instance, context, "operator-batch-42")
```

Native methods are `loom_control:bulk_cancel/3` and `loom_query:bulk_result/3`.
Commands have `schema_version: 1`, `command_id`, a nonblank UTF-8 `reason` of at most
4,096 bytes and `targets`: 1..20 distinct maps containing `workflow_id` and
`expected_revision`. No filters, scope selectors or client-supplied per-item command
IDs are accepted. Trusted context is validated before authorization/storage access.

The target set is frozen. Sorting makes input order irrelevant; adding/removing a
target, changing its revision or changing the reason under an existing command ID
returns `idempotency_conflict`. The key is scoped to the instance namespace and
full context scope. The creating actor ID is also bound; another actor cannot
execute or read that batch. A changed authority reference for the same actor still
requires current host authorization.

This is bounded fan-out, not atomic all-or-nothing cancellation across runs. Every
target uses existing revision-bound cancellation. A run changed since review is
rejected with `stale_revision`; the engine does not refresh its revision and cancel
it anyway. A new decision requires a new reviewed command.

## Results and explicit continuation

Responses contain command identity, operation, reason, creation/update timestamps,
`results` and counts of currently visible outcomes. Each row repeats the supplied
workflow ID/revision and has one of these statuses:

| Status | Meaning |
| --- | --- |
| `accepted` | Cancellation committed; includes its per-workflow receipt |
| `rejected` | Definitive command error, such as stale revision or forbidden cancellation; includes its code |
| `pending` | No definitive batch outcome yet; resubmit the identical batch explicitly to continue |
| `withheld` | Current scope/ownership/read permission does not permit exposing the outcome |

Accepted cancellation is a request, not proof an external effect stopped. Batch
`complete` means all targets have definitive receipts/rejections, not that all
workflows finished or every cancellation succeeded. `pending` means some items
remain unresolved. Counts do not reveal withheld outcomes. Whole-batch progress
is visible to the authorized creator even when item details are withheld.

No startup task or background scheduler resumes batches. Reads never dispatch.
The caller should retain the original command and ID. A one-second processing
budget is checked between items; an in-flight single-run cancellation can exceed
that budget and retains its existing 10-second coordinator timeout. Host policy
callbacks must return promptly. Concurrent submissions of the same batch return
current progress while one caller holds the local dispatch lock.

Definitive rejections remain recorded on replay, even if policy later changes.
An unavailable response or exception leaves the item pending and stops that
invocation. Never infer that a timed-out cancellation did not commit.

## Authority and audit

`bulk_cancel` authorizes the full canonical command before binding and again before
each pending item. Every dispatch also runs the existing native `cancel` check with
that workflow and its derived command. Revocation between items stops further
dispatch and preserves partial progress.

`read_bulk` authorizes `{schema_version: 1, command_id}` for the current creator and
scope. Both command and query responses recheck each workflow's scope/ownership
and `read` authority; missing or unreadable targets return withheld rows. Batch
permission never replaces per-workflow command/read permission.

The immutable manifest records creator, scope, exact targets/revisions and reason.
Per-item receipts and workflow cancellation events retain normal command/actor
audit. Derived item IDs are stable across retries and receipt recovery. Hosts use
the public SDK to inspect outcomes, never the internal batch store directly.

## Persistence and interruption

A typed `bulk_commands` namespace is added within the existing scoped-record
table. Its internal payload has version 1; unknown versions fail closed. Physical
table layouts/indexes remain schema 4. This additive namespace does not rewrite
existing workflow records. Full-node Mnesia backups include it; ETS retains its
ephemeral semantics. Downgrade behavior and importing bulk records through the
legacy standalone importer are not qualified.

The manifest commits before cancellation. Each cancellation's own receipt commits
with its workflow transition, then the batch records that receipt. If a caller
dies in between, exact resubmission derives the same item command ID and recovers
the already committed receipt without duplicating the accepted transition.
The local dispatch lock is released when its owner dies. This relies on the
supported single active owner per instance; it is not distributed leader fencing.

Batch records and receipts currently have no expiry/deletion API. Event-window
pruning does not remove them. Each record is bounded by 20 items, but total batch
history grows with submissions; archival/receipt expiry remains separate
[storage lifecycle work](../decisions/0007-mnesia-storage-and-growth-boundaries.md).

The existing 18-series API telemetry remains unchanged: dispatched per-run cancel
calls are counted normally, while batch envelopes/result reads have no new metric
series. No OpenTelemetry tracing is added by this slice.

## Qualification

Protocol tests reject empty/duplicate/oversized target sets, invalid revisions,
extra selectors and blank/oversized reasons. ETS and Mnesia fixtures exercise
mixed outcomes, immutable binding, reordered replay, scope/instance/actor
isolation, revoked bulk/read/item authority, concurrent callers, partial progress
and an interrupted caller whose cancellation commits before the batch outcome.
Three disposable VMs qualify abrupt Mnesia reopen and fresh full backup restore
of that receipt gap. SDK tests exercise builders and both public APIs.

Complete candidate results belong in [validation history](../validation.md).
Dashboard controls must later add server-owned selection, explicit preview/reason,
current host UI permission checks, bounded asynchronous dispatch, per-item results
and safe reconnect handling without changing the frozen command.
