# Explicit retry after verified safety

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

Status: implemented D3 checkpoint, 2026-09-18. This extends explicit continuation with
one exact retry target. [Delayed retry](delayed-retry.md),
[fixed-DAG repair guards](repair-progress.md) and [standalone import](standalone-import.md)
have separate qualification. This command adds no inferred retry policy or change
to the submitted graph/input. See [D3 qualification](../d3-qualification.md) for
the supported profile and deferred production transport/dynamic-planning boundaries.

## Command and evidence

```elixir
{:ok, snapshot} = Loom.get(instance, context, workflow_id)
command = Loom.Workflow.retry(snapshot, step_id, attempt_id, "host-command-id")
Loom.retry(instance, context, command)
```

The version-1 command has `schema_version`, `command_id`, `workflow_id`, `step_id`,
`attempt_id` and `expected_revision`. Unknown fields reject. It shares the serialized
continuation owner, durable command receipt and original absolute deadline. Reusing
an accepted command returns its receipt under fresh authority; changed content or
reuse across command types conflicts.

Only a suspended workflow with a compatible pinned registration contract qualifies.
The exact target must be its step's latest dispatched attempt and have a successful
host-verified inspection reporting `safely_retryable`, with correlated identity,
original generation/input digest and an opaque receipt. A raw execute/submit result,
a failed inspection, an old retained observation after a failed check, or an operator's
assertion does not qualify. Failed, cancelled, completed, running and uncertain
observations alone grant no retry. A rejected gate cannot be bypassed.

All other dispatched operations must have completed or already been superseded by an
authorized retry; completed tasks/outputs/approvals remain intact. This checkpoint
handles one unresolved retry target per command, not several simultaneously unresolved
branches. Undispatched remaining steps can continue after dependencies are satisfied.
Active inspections block acceptance. The public `snapshot.continuation.retry` gives
eligibility/reason, exact logical step/attempt and next admission ordinal. Eligibility
is not authority or a promise that capacity/budget admission will succeed.

## Host authority and fence

The host explicitly authorizes `:retry`. Its resource is the original operation
envelope plus `result` (the verified retry-safe certificate), `command` and the persisted
`definition`. Check that this exact original operation can no longer produce a
conflicting effect: for example, a durable fence prevents a late original commit.
Missing evidence, a killed local process or a sent cancellation request is insufficient.

Retry authority is checked before/after old-tree teardown, at replacement-tree
activation, before creating the new dispatch intent, and in the worker immediately
before invocation. Remote submission checks it again at invocation. Ordinary current
`:execute` and `:submit_operation` authority still apply using the original workflow
context; the retry request does not transfer workflow ownership to its requesting actor.
No host callback runs inside a retryable storage transaction.

A new envelope has a new attempt/operation ID and increased generation, with unchanged
input digest and original deadline. Optional `retry_of` contains the prior
`attempt_id`, `operation_id`, `generation` and private `receipt_ref`. The host executor
must verify that proof at its effect boundary. It does not inherit the old remote
handle. Result identity must match the new envelope; a late result for the old attempt
cannot complete it. The engine does not create a fence for an arbitrary external API.

The dashboard fixture demonstrates a local host Mnesia boundary: attempt one is
cancelled before any draft write; only its persisted cancellation fence is translated
into retry-safe evidence. Attempt two verifies that fence before committing its own
draft. Late original commits are rejected before and after VM restart. This guarantee
covers the fixture's transactional host writes, not network/external executors.

## Durable transition, history and budgets

Acceptance atomically records the actor, reviewed revision, step/attempt,
`workflow_retry_requested` event and receipt; it marks the prior attempt `superseded`,
freezes its retry-safe certificate, and records the pending retry context. Original
intent/result/check evidence remain retained. The graph's completed steps are
preserved, and eligible unfinished tasks return to dependency waiting. Activation
uses the existing one-use continuation marker and appends `workflow_resumed` with
`action: retry` before any task dispatch.

A superseded attempt releases its outstanding-operation slot. Its verified charges
remain charged; unknown usage remains reserved. The new admission must acquire its
own outstanding-operation and budget reservations atomically. The budget is not
transferred or reset, even if this makes the new admission fail. Final usage for a
retry-safe result still requires separate `settle_usage` verification of the final
total. A later usage-only inspection of a superseded attempt can settle that usage
without changing its frozen certificate, task output or newer attempt.

Total persisted admissions count against `limits.max_steps`; each step's admissions
count against `limits.max_attempts`, including denied or never-dispatched attempts.
Accepted retry requests share the 32-command continuation limit with resume requests.
Each attempt projects public retry provenance, never the private certificate/receipt.
The dashboard retains both attempts and explains which one was superseded.

## Interruption

A crash never schedules or replays a retry automatically. If acceptance committed but
no new dispatch intent did, the old certificate remains attached to the superseded
attempt. A fresh **retry** command, with fresh retry authority and current limits, is
required; `resume` cannot bypass it. Another undispatched admission can increase the
next ordinal and exhaust the limit even though no extra external invocation occurred.

Once the new attempt has dispatched, unresolved effects require their own inspection.
The older certificate cannot authorize retrying that newer operation. After the new
attempt completes, ordinary explicit continuation can proceed with completed work
preserved. Old request replay returns the original receipt and starts nothing.
Acceptance is not proof that activation, admission or downstream work succeeded.

## Qualification

Native tests cover ETS/Mnesia, racing commands, stale/conflicting input, outcome
rejection, authority and dispatch-time revocation, bounded cumulative/per-step
admissions, budget retention and late usage, and interruption between request commit
and activation followed by a Mnesia reopen. Host LiveView and Chromium validate exact
confirmation, permission revocation, both attempts, keyboard/mobile layout and reload.

`python3 scripts/check_host_retry.py` runs three disposable VMs with two abrupt exits.
The original host fence, inspection certificate, separate verified charges, new
attempt identity, command receipt and original deadline survive. The late original
commit remains fenced, and fresh continuation preserves the completed retry. The
existing backup/restore qualification remains a regression check. No paid provider
or LLM API is involved.

The subsequent [delayed retry checkpoint](delayed-retry.md) adds an explicit schedule
command with due-time revalidation and exact cancellation. The immediate `retry`
command still creates no automatic schedule.
