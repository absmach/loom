# UX-05 timing coverage audit

Audited 2026-09-26. The first increment used `Loom.get/3` snapshot attempts;
the second adds authorized retained-attempt discovery through `Loom.attempts/4`.
The third records the latest approval wait per gate in the same transition commit.
The fourth records latest dependency waits. The timeline uses flat attempt rows;
independent step-wait details are available in the inspector.
Graph remains the default.

| Evidence | Existing public contract | Timeline treatment |
| --- | --- | --- |
| Run identity and creation | `workflow_id`, `created_at_unix_ms`, current revision | Absolute UTC origin, scoped to this run |
| Operation attempt identity | Step ID + `attempt_id`; per-step attempt `number` | Exact inspector links; retries remain separate flat rows |
| Queue boundary | `queued_at_unix_ms` written at scheduler admission | Queue span only when a valid start is also recorded |
| Start boundary | `started_at_unix_ms` written at scheduler launch | Recorded engine start, not remote-provider start |
| Finish boundary | `finished_at_unix_ms` written at scheduler settlement | Recorded engine interval, not proof an external effect ceased |
| Duration | Scheduler `max(0, finish - start)` in wall-clock milliseconds | Draw from ordered endpoints; reversed endpoints show clock-order error rather than a zero span |
| Running/uncertain attempt | Finish may be null; recovery can mark uncertain without filling timestamps | Show recorded points; never extend to browser now or invent an end |
| Approval wait | Latest recorded entry/exit of `waiting_gate`, revisions and exit status | Closed ordered interval or known boundary points; earlier coverage explicit |
| Dependency wait | Latest recorded entry/exit of `waiting_dependencies` for steps with prerequisites | Inspector boundary evidence; no invented attempt or causal attribution |
| Retry scheduling / repair | Separate continuation, schedule and repair projections | Inspector remains source; no synthesized wait spans |
| Concurrency | Overlapping engine timestamp intervals | Shared UTC axis; overlap is not a causal relationship or worker-utilization measure |
| Causality | Definition dependency IDs; attempt numbers local to each step | Rows in definition/attempt order; graph remains dependency view; no time-derived edges |
| Events | Per-run sequence, `at_unix_ms`, type/data; retention floor and cursor | History stays separate; events are not paired into spans |
| Snapshot attempt coverage | Latest five per step plus total `attempt_count` | Inspector selector retains the tail; timeline discovers older attempts through the paging API |
| Older exact attempt | `Loom.attempts/4` discovers IDs; `Loom.attempt/5` reads exact evidence | Exact inspector links from every retained page |
| Event retention | `event_history.truncated`, oldest/latest cursors; independent of attempts | Visible warning; truncated events do not imply attempt timings were reconstructed |
| Producer/model/tool spans | Activity reports lack a common span/parent contract | Not plotted; no conversion from event count to model call count |
| Child runs | No public parent/child execution projection here | Not plotted or inferred |
| Clock | Engine `erlang:system_time(millisecond)` wall clock; no synchronization uncertainty field | UTC placement; chronology anomalies explicit; no claim of monotonic/distributed-clock accuracy |
| Bounds | Authorized bounded attempt scan and pages of 40 rows | No per-row timing queries; bounded zoom 1/2/4/8; opaque cursor in URL |

Sources: `apps/loom_core/src/loom_workflow.erl` snapshot/attempt projection;
`loom_scheduler.erl` admission, launch and settlement; `loom_event_history.erl`;
`packages/loom_elixir/lib/loom.ex` get/attempt/events contracts.

## Retained-attempt paging contract

`Loom.attempts(instance, context, workflow_id, options)` wraps native
`loom_query:attempts/3` with protocol type `attempt_list`. Options are `limit`
(1–100, default 40), `cursor` (opaque, at most 1024 bytes, empty starts at row 0),
and `attempt_scan_limit` (1–10,000, default 10,000). Unknown fields are rejected.

Every read validates the request, checks current workflow scope and read policy,
then rechecks ownership inside one read transaction. The response contains
`workflow_id`, `workflow_revision`, `as_of_unix_ms`, `rows`, `total_rows`,
`total_attempts`, `offset`, `limit`, `previous_cursor`, `next_cursor`, and
`timing_bounds: %{first: ..., last: ...}`. Unavailable cursors/bounds are null.
Each row identifies `step`, `kind`, `status` and `attempt`. Unattempted steps have
null attempts; attempts expose only ID, numeric ordinal, status, queue/start/finish
and recorded duration. Operation payloads, logs and authority are absent.

The additive `step_timings` list contains one entry per step represented on the
current page: `step`, `kind`, current step `status`, `retained_attempt_count`,
`dependency_wait` for steps with prerequisites, and `approval_wait` for gates.
The count covers all retained attempts for that step, allowing the UI to disclose
partial groups at page boundaries. Waits are not attached to attempts and do not
add rows or change `total_rows`/`total_attempts`. For compatibility, gate rows still
include their existing `approval_wait`. Latest waits are available on every page
containing the step, independently of which attempts appear on that page.

Rows follow definition step order, then numeric attempt number, then attempt ID
as a tie-breaker. Membership hashes include step IDs and attempt IDs/numbers,
including placeholders for unattempted steps. Cursors bind instance, exact scope,
workflow and page size, plus membership and aligned page offset. They confer no
access and are not signatures. Malformed or differently scoped cursors return
`invalid_cursor`; insertion/removal/reordering returns `stale_cursor`. Status and
timestamp changes keep a cursor valid. The UI clears unavailable page rows and
requires an explicit refresh; it never substitutes a five-attempt snapshot tail.

Pages are current coherent reads, not frozen historical snapshots. Revision and
as-of time identify each read. Bounds cover all retained attempt timestamps, latest
approval/dependency-wait endpoints and workflow creation, so pages share an axis within an unchanged timing set. Polls
may update this axis as real timestamps arrive. Scope changes and revoked read
permission clear the run evidence. A selected attempt remains pinned while paging
or refreshing, even if its row is off-page.

The scan fails with `query_limit_exceeded` rather than returning a partial page.
PostgreSQL additionally limits aggregate parent-record transfer to 64 MiB before
decoding, does not hydrate operation-field children, and uses the existing
short-lived query worker (10-second deadline / 256-MiB heap limit). Existing compact
SQL projections omit timing, so this read uses stored parent timestamps without
requiring a schema migration. Attempt retention is independent of event retention;
counts describe currently retained rows, never proof that no older attempt existed.
`step_timings` is bounded by distinct steps on the page (at most the page limit).
Stored wait maps remain bounded by the definition's 1024-step limit. The cursor
ceiling remains 10,000 attempts plus 1024 placeholders; the row layout and cursor
membership are unchanged by this increment.

## Approval-wait contract

Gate rows in `Loom.attempts/4` also expose `approval_wait`: `state`
(`not_recorded`, `open`, `closed`), `started_at_unix_ms`, `finished_at_unix_ms`,
`start_revision`, `finish_revision`, `duration_ms`, `exit_status`, `occurrence`,
`omitted_occurrences` and `earlier_history_unknown`. Unavailable values are null.
The workflow metadata stores one latest wait per gate (at most the definition's
1024 steps), independently of event retention. Reentry replaces the interval and
increments its occurrence count; the UI discloses omitted earlier waits.

The engine writes entry and exit boundaries using the same timestamp, revision and
transaction as the corresponding persisted status transition. Reads, duplicate
commands and unrelated updates do not move them. Leaving `waiting_gate` records the
actual exit status: approval, rejection, cancellation and recovery are distinct.
Recovery's `uncertain` boundary records when the engine observed the transition;
it is not an approval or proof of when external work stopped.

Only newly created workflows have complete timing coverage from creation. Older
workflows retain `earlier_history_unknown: true`; closing a legacy wait records
its end with a null start. Existing events are never used to reconstruct a start.
Open waits show known points without a growing duration. Reversed wall-clock
endpoints retain their raw values but have null duration and no interval bar.
Equal endpoints have zero duration without an artificial minimum-width span.

Gate identity remains unchanged across wait occurrences and timestamp updates,
so these changes do not invalidate paging cursors. The snapshot contract is
unchanged; the additional evidence is available through authorized paged reads.
No schema migration is required for the additive workflow metadata.

## Dependency-wait contract

For steps with nonempty `dependencies`, the engine records the latest residence in
`waiting_dependencies` through the same shared boundary recorder as approval
waits. A root step's startup admission is not called a dependency wait. Projection
fields and null/legacy/clock/reentry semantics match `approval_wait`; an independent
`dependency_timing_version` marks new workflows with coverage from creation.
Stored wait maps contain at most one record per dependent step, independently of
attempt and event retention. No database migration is required.

Entry/exit timestamps and revisions share the authoritative transition commit.
`ready` (operation) or `waiting_gate` (gate) means dependencies were released;
`cancelled`, `failed` and `uncertain` remain separate outcomes. Gate dependency exit
and approval entry can therefore share exactly the same timestamp and revision.
The duration includes the engine's readiness notification/processing delay. It is
not a measurement of a particular predecessor's work or exclusively blocked time.
No dependency edges, critical path, or child-run causality are inferred from it.

The timeline renders each retained attempt directly, with colored queue/execution
segments and no grouping. Gates retain their approval-wait row. Independent
latest dependency/approval wait details appear under **Latest step waits** in the
selected step inspector while Timeline is active. A labeled dependency-wait
segment shares the queue/execution track and height in the first visible row for
each step on a page. It has its own step-only link and boundary markers; unknown
duration stays explicit in the label and inspector. The segment is a display
position for step evidence, not attribution to that row's attempt: execution
spans and durations remain unchanged. It is not repeated on every retry and adds
no extra rows or grouping. Each page containing the step has its latest wait.
Alignment does not assert that a latest step wait belongs to the displayed retry.
Where records overlap, attempt marks stay in front and remain clickable; the
independent wait is still available through its keyboard link and inspector.

Inspector evidence uses `step_timings` from the current page. A selected step may
remain pinned while browsing another page; if its timing metadata is absent, the
inspector explicitly reports unavailable evidence rather than retaining stale
values or fabricating a zero duration. Root steps have no dependency wait.

Reentry replaces the latest wait and increments its occurrence count, disclosing
omitted prior waits. It implies no association with an attempt. Reentry and boundary
updates do not change page membership. Missing old evidence stays unavailable;
event history is never backfilled into waits. The existing exact step/attempt URL
selection and mobile focus behavior remain unchanged.

## Delivery boundary

The optional timeline shows **retained attempts and latest waits**, not a complete
execution trace. It shares the existing lower inspector/history layout and exact target
selection. Missing timestamps are not zero-length execution. Expired workflow
events remain visible as a separate warning; no durations are reconstructed from
logs or events. The dashboard consumes only public SDK reads.

Retained-attempt discovery and latest approval/dependency waits are implemented.
UX-05 remains in progress: model/tool span identity and child-run causality need explicit
producer contracts and validation before broader trace coverage or a default-view
change can be considered.
