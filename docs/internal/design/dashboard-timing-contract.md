# UX-05 timing coverage audit

Audited 2026-09-26 before adding a dashboard timeline. The first increment uses
only the already-authorized `Loom.get/3` snapshot. Graph remains the default.

| Evidence | Existing public contract | Timeline treatment |
| --- | --- | --- |
| Run identity and creation | `workflow_id`, `created_at_unix_ms`, current revision | Absolute UTC origin, scoped to this run |
| Operation attempt identity | Step ID + `attempt_id`; per-step attempt `number` | Exact inspector links; retries remain separate rows |
| Queue boundary | `queued_at_unix_ms` written at scheduler admission | Queue span only when a valid start is also recorded |
| Start boundary | `started_at_unix_ms` written at scheduler launch | Recorded engine start, not remote-provider start |
| Finish boundary | `finished_at_unix_ms` written at scheduler settlement | Recorded engine interval, not proof an external effect ceased |
| Duration | Scheduler `max(0, finish - start)` in wall-clock milliseconds | Draw from ordered endpoints; reversed endpoints show clock-order error rather than a zero span |
| Running/uncertain attempt | Finish may be null; recovery can mark uncertain without filling timestamps | Show recorded points; never extend to browser now or invent an end |
| Approval / dependency wait | Current step status and dependency IDs; no paired interval fields | Selectable untimed row, explicit timing unavailable |
| Retry scheduling / repair | Separate continuation, schedule and repair projections | Inspector remains source; no synthesized wait spans |
| Concurrency | Overlapping engine timestamp intervals | Shared UTC axis; overlap is not a causal relationship or worker-utilization measure |
| Causality | Definition dependency IDs; attempt numbers local to each step | Rows in definition/attempt order; graph remains dependency view; no time-derived edges |
| Events | Per-run sequence, `at_unix_ms`, type/data; retention floor and cursor | History stays separate; events are not paired into spans |
| Snapshot attempt coverage | Latest five per step plus total `attempt_count` | Explicit omitted-attempt count; local paging covers snapshot rows only |
| Older exact attempt | `Loom.attempt/5` can read a known ID under current authority | Existing exact-attempt inspector works; no discovery of omitted IDs from a timeline page |
| Event retention | `event_history.truncated`, oldest/latest cursors; independent of attempts | Visible warning; truncated events do not imply attempt timings were reconstructed |
| Producer/model/tool spans | Activity reports lack a common span/parent contract | Not plotted; no conversion from event count to model call count |
| Child runs | No public parent/child execution projection here | Not plotted or inferred |
| Clock | Engine `erlang:system_time(millisecond)` wall clock; no synchronization uncertainty field | UTC placement; chronology anomalies explicit; no claim of monotonic/distributed-clock accuracy |
| Bounds | Existing snapshot query; locally rendered pages of 40 rows | No per-row SDK queries; bounded zoom 1/2/4/8; URL page is presentation state |

Sources: `apps/loom_core/src/loom_workflow.erl` snapshot/attempt projection;
`loom_scheduler.erl` admission, launch and settlement; `loom_event_history.erl`;
`packages/loom_elixir/lib/loom.ex` get/attempt/events contracts.

## Delivery boundary

The optional timeline is a **snapshot attempt view**, not a complete execution
trace. It shares the existing lower inspector/history layout and exact target
selection. Missing timestamps are not zero-length execution. Incomplete snapshot
coverage and expired history remain visible. No private storage reads, engine
changes or extra model/provider calls are needed.

UX-05 is not complete until all retained attempts can be discovered through an
authorized bounded public paging contract, and wait/causality instrumentation is
sufficient for the required fixtures. A later contract must specify stable cursor
binding, ordering under retries, per-attempt visibility, scan limits, retention
and clock semantics before replacing Graph as the default. Model/tool spans and
child-run links remain separate producer-contract work.
