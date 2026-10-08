# Bounded bulk cancellation

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

D5 implements native/SDK bulk cancellation and opt-in dashboard selection, preview,
confirmation and durable outcome inspection.
[Bulk retries](bulk-retry.md) also have native/SDK commands and opt-in dashboard
controls. [Runtime capacity](runtime-capacity.md) and
[recurring schedules](recurring-schedules.md) are implemented under separate
contracts; [D5 qualification](../d5-qualification.md) records their combined scope.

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
table. Cancellation payloads retain internal version 1; retry payloads use the
separate version-2 format described in the retry contract. Unknown versions fail
closed. Bulk operations retain the existing physical table/index layouts and do not
rewrite workflow records. The later [runtime capacity slice](runtime-capacity.md)
advances the instance schema marker to 5 without changing these bulk formats. Full-node Mnesia backups include it; ETS retains its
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

## Dashboard workflow and host integration

Hosts opt in with `bulk_actions(access) -> [:cancel]` and
`authorize_action(:bulk_cancel, access, command) -> :ok`. Existing resolvers gain
no bulk controls by default. The existing per-run `actions/2` must offer `:cancel`.
The bulk authorization callback receives the complete frozen command and must
approve that decision for the current actor; native `bulk_cancel`, `cancel`,
`read_bulk` and workflow `read` policies remain authoritative. Callbacks must be
prompt and idempotent for the command ID.

The Runs list allows selecting up to 20 running/approval-waiting rows across
pages, filters and UTC ranges. Browser events supply only the displayed ID/revision
as a selector: the stored target comes from the server's rendered row. Preview
lists every selected name, workflow ID and original revision. It never refreshes
those revisions silently. Confirmation accepts only a nonblank reason; client
identity, scope, command IDs and injected targets cannot replace the server's
selection. Unconfirmed selection is cleared on workspace changes, leaving the list,
access changes and remount. A denied read also removes the preview on refresh.
Refreshing a nonempty selection adds at most 20 public workflow reads for current
visibility/capability checks. An open batch adds a receipt read; no private store
scans are introduced. D4's earlier load matrix does not qualify this extra work.

One asynchronous task per LiveView dispatches a confirmed batch. Duplicate
confirmation/continuation events cannot launch a second task in that view; native
batch locking/receipts cover separate callers. Session resolution and host
permission are checked before launching and again in the worker. Continuation
checks current per-run UI permission for unresolved targets; accepted/rejected
items need not offer cancellation again. The bulk host callback still receives
the whole immutable command. Native policy checks each dispatched item. Filtering
remains responsive while cancellation is running. The native 20-item bound,
one-second between-item budget and single-run timeout remain unchanged; this is
not a global rate limit or permission to use slow synchronous host callbacks.

Before dispatch, a `batch` bookmark is patched into the current workspace URL.
Reconnect, reload and periodic refresh use only `Loom.bulk_result`; they never
send cancellations. Native receipts supply the creator-bound command identity,
targets/revisions and reason used by an explicit **Continue this batch** action.
Pending results are not automatically retried. A bookmark reached before the
manifest commits reports that its result is not available and retries reads only.
An unknown or inaccessible bookmark cannot construct or dispatch a new batch.
The confirmation form disables LiveView form recovery.

Results show accepted, rejected, pending and withheld rows with current visibility.
No receipt payload from a finished task is rendered directly: completion reloads
through the public read API and current session. Changing workspace or losing
access cancels the local task and discards its late response, but cannot retract
a cancellation already committed by the engine. Closing a batch removes it from
the view, not from durable storage; its saved URL can reopen it. No batch-history
catalog or receipt expiry UI is implemented.

## Qualification

Protocol tests reject empty/duplicate/oversized target sets, invalid revisions,
extra selectors and blank/oversized reasons. ETS and Mnesia fixtures exercise
mixed outcomes, immutable binding, reordered replay, scope/instance/actor
isolation, revoked bulk/read/item authority, concurrent callers, partial progress
and an interrupted caller whose cancellation commits before the batch outcome.
Three disposable VMs qualify abrupt Mnesia reopen and fresh full backup restore
of that receipt gap. SDK tests exercise builders and both public APIs.

Dashboard package tests cover explicit opt-in and malformed host callbacks. Host
LiveView fixtures exercise cross-page bounds, filtering, forged targets/revisions,
blank reasons, partial outcomes, duplicate submission, current UI/native authority,
asynchronous responsiveness, workspace cleanup, pending reconnect/continuation,
withheld outcomes and closing/reopening receipts. Desktop/mobile Chromium covers
keyboard selection and confirmation, preview persistence across refresh, scoped
filtering, saved results and passive reconnect/reload.

Complete candidate results belong in [validation history](../validation.md).
