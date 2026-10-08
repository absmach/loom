# Explicit workflow continuation

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

Status: implemented D3 checkpoint, 2026-09-18. A suspended fixed DAG can continue
only when every dispatched operation has verified successful completion. Outcome
inspection itself still leaves the run suspended. Retrying dispatched failed,
cancelled or uncertain work is not authorized by continuation. A retry-safe
observation requires a separate explicit retry contract.

The subsequent [explicit retry checkpoint](explicit-retry.md) now handles one
verified `safely_retryable` target through a separate command and authority. The
`resume` command retains the stricter no-dispatched-work retry boundary below.

## Command and authorization

```elixir
{:ok, snapshot} = Loom.get(instance, context, workflow_id)
command = Loom.Workflow.resumption(snapshot, "host-generated-command-id")
Loom.resume(instance, context, command)
```

The version-1 `resume` command contains `command_id`, `workflow_id` and
`expected_revision`. It accepts no replacement input, definition, deadline, budget,
step selection or authority. Current host `resume` authorization receives the
requesting context, command and persisted definition. It is checked before tearing
down the old suspended tree, again before request commit, and at activation. Each
new operation also uses ordinary dispatch authorization with the original workflow
context. Resume does not transfer ownership to the requesting actor.

Same-command replay returns the durable receipt after fresh authorization; changed
content conflicts. Competing commands serialize through the instance recovery owner
and stale revisions reject. The receipt means the continuation request was accepted;
it does not promise successful activation or completion. A lost reply can be queried
and retried with the same command ID.

## Eligibility and retained evidence

The public snapshot `continuation` contains eligibility/reason, lifecycle status,
continuation count/limit, remaining step and operation counts, cumulative admissions,
attempt limits and the original absolute deadline. It exposes no private host
context, operation registration or receipt.

Completed tasks retain their outputs, execution history and approvals. Only unfinished
tasks without dispatched operation intent can become ready again. A modern admission
record proves the no-dispatch boundary; legacy missing intent alone is insufficient.
Rejected/failed gates cannot be bypassed. Active inspections block continuation.
Never-dispatched admissions interrupted by restart can be admitted again, with a new
attempt ID and increased ordinal/generation. Their prior evidence remains queryable.

Initial admission pins operation module/effect/dispatch/reservation registrations,
budget-enabled mode and policy module. Resume requires the same contract. The
persisted graph already pins operation and policy versions. Host callback options
and code hashes are not pinned: hosts must version semantic changes and preserve
compatible configuration. Older runs without the pin remain queryable but cannot
resume. Current instance capacity and budget ceilings still apply at admission.

`limits.max_steps` bounds total persisted operation admissions, including denied and
never-dispatched attempts. `limits.max_attempts` bounds admissions for each operation
step. Both are checked from persisted executions inside the admission transaction;
resume also verifies room for all pending operations. There are at most 32 accepted
continuations. No clock, counter or budget resets on resume. Existing settled charges
and unresolved usage reservations remain in the budget ledger; completion evidence
does not imply free usage.

## Commit, activation and interruption

The old suspended project tree is stopped before the command commits. One transaction
preserves completed tasks, resets eligible unfinished tasks to dependency waiting,
records an active requested continuation, and appends `workflow_resume_requested`
with actor, command and reviewed revision plus its receipt. The replacement tree
activates only with the matching private request token and fresh authority before
the original deadline. Activation commits `workflow_resumed` and consumes the pending
marker before any task starts.

Ordinary project/instance/VM restart suspends interrupted work and marks continuation
interrupted. It never replays a stored request automatically. A crash before activation
or after activation requires another explicit command; replaying the old receipt
admits no work. ETS remains ephemeral. Mnesia uses the existing transaction and local
log-sync durability profile; this adds no distributed executor delivery guarantee.

## Dashboard and qualification

Hosts explicitly offer `:resume` through `actions/2` and approve it through
`authorize_action/3`. The dashboard shows eligibility, retained limits and a
**Resume workflow** confirmation bound to the reviewed revision and remaining steps.
UI permission is followed by independent native authorization.

Native tests cover ETS/Mnesia continuation, unresolved outcome rejection, stale and
replayed commands, concurrent requests, original deadline/contract/count limits,
rejected gates, interrupted queued admissions with generation two, and a crash after
request commit before activation. Host LiveView and Chromium cover confirmation,
completed evidence, the next approval, keyboard use, reconnect and mobile layout.
The four-VM host qualification preserves charges and outputs across three abrupt
exits, including a resumed workflow, and proves old receipt replay does not resume.
No LLM/provider calls are required.
