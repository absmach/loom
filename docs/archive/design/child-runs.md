# Declared child runs — UX-05

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

2026-09-27. A host may submit a separate Loom workflow with an explicit parent
attempt. This is an immutable declared relationship, not a relationship inferred
from tool names, logs, overlapping execution, or CLI subagent attribution.

## Submission and identity

`Loom.submit_child(instance, context, command, parent)` adds `parent_run` to the
normal submission. Native `loom_control:submit/3` accepts the same optional field.
It contains exact `workflow_id`, `step_id`, `attempt_id`, and optionally `span_id`.
All fields are native bounded IDs; no caller-provided labels or payloads are copied
into the relationship. The normal submission digest binds the complete reference.

The parent must exist in the same instance and scope, its workflow must be active,
and the referenced step must own a running attempt. An optional span must already
be retained by that attempt. A finished span is allowed: causality is not interval
containment. Read authority on the parent and normal submit authority on the child
are required. This is a trusted host declaration; it does not prove that code inside
the parent worker made the submission. No worker capability or new policy action
is implied. The host sees the parent reference in the normal submit command.

Preflight returns `invalid_parent_run`, `child_run_limit_reached`, or the ordinary
scope/authorization error. The submission transaction rechecks the current parent
and capacity, and commits the new project, submission event and parent-attempt
index together. If the parent changes between preflight and commit, startup fails
without either new record (the existing control boundary returns `unavailable`).
Host policy runs outside the database-only transaction. No database migration is
needed: the child stores its immutable submission reference and the parent's
existing activity record stores a bounded child-ID index. Shared activity,
measurements and span writes preserve this index.

Only a newly created child can acquire a parent. An existing command with the same
digest replays its receipt even after the parent finishes; a different parent or
other command change conflicts. Ordinary runs cannot be retroactively linked.
Self-links and cycles are impossible because the parent exists before the child's
creation and the relation cannot change. A new parent retry has its own attempt
identity and child list. Children of earlier attempts remain attached to those
attempts. External engines, cross-instance links, cross-scope links and provider
subagents are outside this contract.

## Bounds and reads

At most 64 child runs may be submitted per attempt. A full list rejects additional
children without creating them; accepted links are never evicted to make room.
The index survives rolling-log eviction and is independent of activity capture
being enabled. Links expire with retained attempt evidence. No global child scan,
recursive fan-out traversal or per-timeline-row query is used.

`Loom.child_runs/6` / `loom_query:child_runs/3` rechecks parent scope/read authority
and exact step/attempt ownership. `limit` is 1–64 (default 64), `after_sequence`
is a nonnegative insertion ordinal (default 0). The response gives retained count,
limit, next cursor, `has_more`, `cursor_ahead`, and `coverage: declared_only`.
Each of at most 64 targets gets fresh scope/read authorization before its name,
status and parent-span reference are projected. Withheld or removed targets expose
only their ordinal and `availability: unavailable`, never their ID or name.
Ordinals are not capabilities. Statuses are individually current observations,
not one atomic multi-run snapshot; refresh from zero for updates.

`Loom.get/3` includes `parent_run: null` for runs without a declaration. A readable
parent includes its current name/status and exact reference. If parent access or
retained attempt evidence is unavailable, only `availability: unavailable` is
returned. Opening either link still goes through normal dashboard access resolution
and SDK reads. A link grants no authority.

## Dashboard and lifecycle

Only the explicitly selected timeline attempt loads its child page, alongside its
span page. Child rows show name, current status and the originating call's retained
label when available. They navigate to the child's own run; they do not draw a bar
on the parent's attempt axis or fabricate an end at the parent's completion.
The child header returns to the exact parent step, attempt and optional span with
Timeline selected. No connector lines or additional selection dots are introduced.
Unknown/withheld targets have no actionable link.

Children execute independently. Parent completion, retry or cancellation neither
waits for nor cancels children; child failures do not change the parent outcome.
Costs, token measurements, deadlines and admission limits remain per workflow.
This feature does not introduce recursive orchestration, joins, cancellation
propagation, or aggregate billing. Those require separate contracts.

The manual sample records two children (a nested successful run and a failed run),
plus a grandchild, with no provider calls. Tests cover transactional storage on ETS
and PostgreSQL, scope/read denial, exact identities, optional spans, replay after
completion, conflicting replay, log eviction, bounded paging/retention, independent
cancellation, browser navigation and cold-VM persistence.
