# Delayed verified retry

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

Status: implemented D3 checkpoint, 2026-09-18. A host can explicitly authorize one
retry at an absolute future time. This extends [explicit retry](explicit-retry.md),
including its exact-attempt certificate, host fence, new reservation and cumulative
limit requirements. It adds no inferred retry policy, recurring schedule, repair
planner, graph expansion or no-progress detection.

## Commands and authority

```elixir
{:ok, snapshot} = Loom.get(instance, context, workflow_id)
command = Loom.Workflow.schedule_retry(snapshot, step_id, attempt_id,
  "schedule-command", System.system_time(:millisecond) + 60_000)
Loom.schedule_retry(instance, context, command)

{:ok, pending} = Loom.get(instance, context, workflow_id)
Loom.cancel_retry(instance, context,
  Loom.Workflow.cancel_retry(pending, "cancel-schedule-command"))
```

Version-1 `schedule_retry` has the exact `retry` fields plus `not_before_unix_ms`,
a positive integer Unix millisecond timestamp. At acceptance it must be in the
future and strictly before the workflow's original deadline. Both `schedule_retry`
and `retry` host authority must allow the original envelope with its verified
retry-safe result, command and persisted definition. Fresh authority is required
for receipt replay, when due, after old-tree teardown, at activation, before intent
and again immediately before invocation. Normal execute/submit authority also applies.
A stored authorization context is input to current host policy, not a durable grant.

Version-1 `cancel_retry` contains `schema_version`, `command_id`, `workflow_id`,
`expected_revision` and `schedule_command_id`. It requires separate `cancel_retry`
authority against the workflow, command and definition. Acceptance atomically cancels
only that exact pending schedule. It does not cancel any existing external effect.
The serialized instance recovery owner orders due activation and cancellation;
a successful cancellation prevents this schedule's activation. If activation has
already won, cancellation rejects. UI button visibility is not an authorization check.

Both commands use reviewed revisions, scoped command IDs and durable receipts.
Identical replay returns the original receipt without creating, cancelling or
activating a newer schedule; conflicting reuse rejects. A workflow can have one
pending schedule and at most 32 accepted schedules over its lifetime, including
cancelled/blocked requests. The 32-continuation and total/per-step attempt limits
remain independent and are checked again when due. Prior commands/events retain
the history; the snapshot projects the latest schedule, its count and limit.

## Waiting, activation and restart

Scheduling records a `workflow_retry_scheduled` event, receipt and private context
atomically while leaving the workflow suspended. It does not supersede the original
attempt, release its reservations or reserve a new attempt yet. Immediate retry,
resume and another schedule cannot bypass the pending schedule. Outcome/usage
inspection remains possible; it may change the evidence or cause due activation to
be blocked while an inspection is running.

Every second after finishing the previous batch, the local recovery owner discovers
due pending schedules from the scoped store. It processes at most 16 per batch,
ordered by due time and workflow ID. The discovery currently scans the instance's
projects; there is no fleet index or claimed large-workload latency bound. Host
policy callbacks and activation take additional time. The timestamp is a not-before
bound, not an exact execution-time promise. The host must maintain a trustworthy
wall clock: backward corrections delay work; forward corrections can make work due
or expire its original deadline. Times are rechecked before activation.

When due, the original exact command is revalidated against current evidence,
contract, authority, deadline and admission limits. Its reviewed revision is not
reused as a current revision check: scheduling itself and later inspections advance
that revision. Instead, activation checks the exact still-pending command, then
atomically consumes it with the ordinary retry transition. Completed work and old
charges remain; the new attempt must obtain its own capacity/budget reservations.
Acceptance never promises that activation, admission or downstream work will succeed.

The public `snapshot.continuation.retry_schedule` has these statuses:

| Status | Meaning |
| --- | --- |
| `not_scheduled` | No schedule has been accepted |
| `scheduled` | Persisted request waiting for its time and current checks |
| `cancelled` | Cancelled before activation; will never activate |
| `blocked` | A due check failed; a public reason is retained and no automatic retry follows |
| `started` | The schedule was consumed by the retry transition; inspect attempts for their outcome |
| `interrupted` | A consumed retry's workflow was interrupted; fresh recovery is required |

Pending schedules survive instance/VM restart and may run when overdue, once normal
recovery completes and current checks pass. A crash before the consuming transaction
commits leaves the pending schedule eligible for discovery. A crash after commit
never automatically repeats activation or dispatch. Recovery suspends the workflow
and marks the consumed schedule interrupted; the existing retry/resume rules decide
which fresh command is permissible. Receipt replay starts nothing. ETS remains
explicitly ephemeral; the qualified persistence profile is local Mnesia.

Quiescent backups now may contain authorized pending schedules. Hosts restoring a
backup must keep schedule authority closed until they have validated the recovery
point and external effects. If the due poll observes that denial, the schedule becomes
blocked and requires a fresh command after validation. Restoring historical state
past newer effects remains outside the qualified backup boundary.

## Dashboard and qualification

Hosts opt into `schedule_retry` and `cancel_retry` separately. The dashboard offers
**Retry in 1 minute**, freezes an absolute time and exact attempt in confirmation,
and shows the saved time/state after reload. **Cancel retry schedule** confirms the
exact schedule identity. The SDK accepts other future times within the original
deadline. Browser parameters cannot replace the stored time, scope, target or revision.
Private authorization context and receipt/fence proof are excluded from projections.

Native tests cover ETS/Mnesia, duplicate/conflicting commands, invalid time, unverified
evidence, early-dispatch prevention, cancellation/stale targets, due-time and invocation
authority revocation, changed evidence, expired deadlines, bounded schedule counts,
retained unknown usage, Mnesia reopen, and interruption after consumption before
activation. Host LiveView/browser checks cover confirmation, current authorization,
server-bound time, mobile/keyboard behavior, cancellation and reload.

`python3 scripts/check_host_scheduled_retry.py` launches three disposable host VMs
with two abrupt exits. It verifies pending discovery after restart, one new attempt,
separate verified charges, the unchanged deadline, the durable host cancellation
fence and consumed receipt replay without reactivation. No provider calls are used.
