# Implementation plan

Updated 2026-09-14. Standalone Loom remains the product: a built-in planner and local
workflow, without a required external control service. Repository-aware planning and
live OpenCode MCP calls are verified.
Worker-to-planner clarification is implemented and its deterministic regression tests
pass; live clarification remains unverified. Requirements are in the [PRD](product-requirements.md).
Initial objective clarification, operator-driven resumption, bounded automatic repair,
follow-up replanning, independent objective-level acceptance, and conservative
finding applicability checks are implemented. **Phase 3 is complete:** 235 deterministic
tests and both controlled live feedback fixtures passed. **Phase 4: reliability and recovery is in progress:** local command
supervision, output bounds, capacity reconciliation across forced-death cleanup,
supervised validation/review job lifetimes, the same-node restart guard
(generalized from acceptance-enabled projects to every project), an opt-in
durable Mnesia store backend, and reconstructing project supervisors from that
durable state after a full node restart are done — a full restart and a
same-node one_for_all restart now converge on identical behavior. Reconciliation
that resumes rather than only halts interrupted work remains — along with two
narrower gaps found while closing the job-lifetime item (see
[validation history](../validation.md#phase-4-validationreview-job-supervision--september-13-2026)).

## Current delivery

| Area | Status |
| --- | --- |
| Markdown intake, initial planning, structural graph validation | Implemented |
| Local execution, five coding adapters, configurable worker models | Implemented |
| Optional Ollama structured planner and reviewer | Implemented; full local workflow not demonstrated |
| Dependencies, shared capacity, branches and worktrees | Implemented |
| Validation, review, retries, escalation, supervised/trusted merging | Implemented |
| CLI/TUI inspection and operator actions | Implemented |
| Complete initial cloud coding workflow | Live acceptance passed |
| Worker MCP tools, scope enforcement, questions and resumption | Implemented; live Claude and OpenCode tool calls passed |
| Repository-grounded planning and planner tool sessions | Implemented; Claude inspection through approved integration passed |
| Blocking worker questions routed to the planner | Implemented; deterministic regression tests passed, live clarification unverified |
| Initial objective clarification and resumption | Implemented; deterministic validation recorded in the validation history |
| Bounded automatic repair and follow-up graph updates | Implemented; deterministic validation and controlled live repair passed |
| Independent objective-level acceptance | Implemented; controlled live acceptance and unmet-criterion follow-up passed |
| Shared finding revision applicability | Implemented; conservative committed-tree checks |
| Local command descendant cleanup and bounded output | Implemented on Linux; deterministic process tests |
| Capacity reconciliation across forced-death cleanup | Implemented; deterministic scheduler tests |
| Validation/review job lifetimes tied to coordinator recovery | Implemented; deterministic scheduler/review/job-supervisor tests |
| Same-node restart guard for every project (not just acceptance-enabled) | Implemented; deterministic project-coordinator test |
| Opt-in durable Mnesia store backend | Implemented; ETS remains the default, deterministic backend tests |
| Reconstructing project supervisors from durable state after a full restart | Implemented; deterministic tests plus an end-to-end boot/crash/reboot check |
| Reconciliation that resumes (not just halts) interrupted work | Remaining |

“Implemented” identifies current code with component coverage, not a claim that every
provider or failure case has passed live acceptance. [Validation history](../validation.md)
is the single record of live results and their limits; [Testing](../testing.md) owns
reproduction commands.

## Phases 1 and 2: standalone baseline

Completed: restore the built-in planner and Markdown submission, retain graph
validation, remove migration-only external contracts and HTTP dependencies, and
verify application wiring and packaging. [ADR 0003](../decisions/0003-standalone-erlang-first.md)
retains the rationale.

The scratch-repository acceptance workflow submitted an objective through the packaged
CLI, ran planning and coding, checked validation and review, inspected the TUI,
verified the supervised approval gate, approved the fixture, and checked the merged
result and completion notification. Four cloud workers passed this complete path.
Local OpenCode tool execution has separate passing evidence; it does not establish
an entirely local planner/worker/reviewer workflow.

## Phase 3: planning and feedback

The planner performs initial decomposition, clarification, and opt-in bounded repair.
Failure-driven plans can revise task instructions and insert follow-up tasks into
the active DAG while preserving started executions and completed history.

Completed context and communication:

- Four stdio tools with validated arguments, bounded records, execution scope, and idempotency.
- Opt-in OpenCode/Claude connection injection without global settings changes.
- Operator questions and blockers, enforced waiting, capacity release, and bounded resumption.
- Actual worker/planning stdio tool calls and live Claude producer/consumer communication.
- Committed repository context, project instructions, and separate read-only planning scopes.
- Bounded Claude planner inspection, baseline-change rejection, and retained call evidence.
- A repository-aware plan completed coding, validation, review, approval, merge, and notification.
- OpenCode with the installed small Qwen model read shared context and published a finding
  through native MCP calls, verified against Loom's audit records.

Completed automatic repair and replanning:

- Structured execution, validation, review, shared findings, and operator answers feed repair decisions.
- The failed worktree's committed HEAD supplies repository evidence; changes invalidate the response.
- The original task retains its contract, worktree, histories, and policy while receiving repair instructions.
- Validated follow-up DAGs delay unstarted consumers; new IDs and current graph completion checks
  preserve dependencies and supervised approval for every added task.
- Per-task execution limits, project planning/task limits, capacity admission, budget rechecks,
  deadlines, and cancellation prevent unbounded or stale continuation.
- Invalid or uncertain plans escalate with visible reasons. Arbitrary graph replacement and new
  prerequisites for a failed task require operator intervention.

Completed objective acceptance and evidence applicability:

- Opt-in assessment runs after all current tasks integrate and evaluates every
  original criterion against revision-pinned repository and retained task evidence.
- Exact criterion coverage, known evidence IDs, closed response schemas, combined
  DAG validation, and repository freshness checks reject incomplete or stale results.
- Unmet criteria produce bounded follow-ups; uncertainty escalates. Added tasks
  preserve objective, policies, dependencies, review, and supervised merge approval.
- Capacity and reported budgets, deadlines, round/task limits, cancellation, and
  stale-result rejection also apply to assessments.
- API, CLI, TUI, notifications, and acceptance history expose criterion reports,
  reasons, revisions, and round-specific retry/abandon actions.
- Same-node restarts preserve acceptance-enabled project evidence and stop
  unfinished work for reconciliation without replaying original tasks.
- Shared findings carry verified/stale/unknown applicability based on resolvable
  commits, ancestry, and an identical committed tree; semantic truth is not inferred.

The September 11 controlled live fixtures passed real Claude repair, resumed coding,
review, approved integration, and objective acceptance. A separate incomplete graph
left a changelog criterion unmet; the assessor created a follow-up, required its
separate approval, and accepted the final result in a second round. The initial
graphs and the injected failure were deterministic fixture inputs.
See [validation history](../validation.md#phase-3-completion--september-11-2026).

Live worker-to-planner and initial-intake clarification remain unverified. Their
deterministic tests cover state transitions; they do not establish live model judgment
quality. Those narrower evidence gaps do not change the demonstrated repair and
objective-acceptance results.

Acceptance requires both a recoverable failure followed by planned repair and a case
where completed tasks leave an objective criterion unmet. The latter must produce
follow-up work or escalation without declaring success or bypassing approval.
Repeated failures must stop at a visible bound. The live fixtures demonstrate both
outcome paths; deterministic tests verify the failure and resource bounds.

[MCP design](mcp.md) defines the implemented planning, worker, and finding-applicability boundaries.

## Phase 4: reliability and recovery

- [x] Supervise local command descendants on exit, cancellation, timeout, and caller death.
- [x] Bound local command streaming and captured output; fail explicitly at the limit.
- [x] Reconcile capacity ownership with asynchronous cleanup after forced death.
- [x] Tie validation/review job lifetimes to coordinator recovery.
- [x] Extend the same-node restart guard — preserve stored history, stop
  unfinished work as interrupted instead of replaying it — from
  acceptance-enabled projects to every project.
- [x] Add `loom_store_mnesia`, an opt-in durable backend implementing the same
  `loom_store_backend` contract with Mnesia `disc_copies` tables and a durable
  ID/event-order counter (the ETS backend's `erlang:unique_integer/1`-based
  counters reset every run, which would corrupt event ordering and risk key
  collisions in a durable store). `loom_store_ets` remains the default;
  nothing using the store changed.
- [x] Reconstruct project supervisors from durable storage at node boot.
  `loom_app:start/2` calls `loom_project_sup_sup:reconcile_from_store/1` after
  `loom_sup` comes up, starting a supervisor for every project
  `loom_project_coordinator:needs_restart_reconciliation/1` flags as still
  needing one (non-terminal, or `failed` specifically pending an unresolved
  restart) — reusing the exact same `initialize_project/3` guard a same-node
  restart already goes through, so both converge on identical behavior.
  Verified end-to-end (not just unit-tested): boot with the Mnesia backend,
  seed a project, stop every application including mnesia, reboot against
  the same directory, confirm the project reconstructs as
  `failed`/`interrupted` with a live supervisor. This only reaches the same
  safely-halted state a same-node restart already produces — it does not
  resume work.
- Reconcile live or uncertain executions before retrying — resuming
  interrupted work, not just halting it safely.
- Exercise crashes, exhausted budgets, pending/failed approvals, and interrupted merges.
- Fix `loom_acceptance_coordinator`/`loom_repair_coordinator`/`loom_question_coordinator`:
  each traps exits but has no `handle_info` clause for an ordinary shutdown signal.
  Found while validating the job-lifetime item above; a first attempted fix (an
  explicit `{'EXIT', Parent, Reason}` clause) showed no measurable effect across
  repeated before/after reproduction and was reverted rather than merged unverified.
  The originally observed 5-second stall is real but its trigger condition is not
  pinned down; needs OTP-level tracing (`dbg`/`sys`), not another guess. See
  [validation history](../validation.md#phase-4-validationreview-job-supervision--september-13-2026).
- Investigate an intermittent stale read of `loom_task` store state immediately
  after a synchronous `mark_ready/1` call under full-suite load
  (`loom_task_tests`); not reproduced in isolation. Same validation entry.

Acceptance: a restarted Loom preserves history and avoids silently duplicating work.
Cancellation, accounting, approval, and escalation must remain correct in the tested
failure cases. Cleanup performed by acceptance scripts does not satisfy runtime
reliability requirements.

## Later scope

Revisit sandboxing, additional execution machines, notification providers, new coding
hosts, or another frontend when concrete requirements justify them. Additional MCP
transports or protocol revisions need their own compatibility work. There is no
scheduled migration to an external planner or execution platform, and model-by-model
testing is not a prerequisite for supporting OpenCode.
