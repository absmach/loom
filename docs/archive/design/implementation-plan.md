# Standalone implementation plan

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

The [complete implementation programme](loom-completion-plan.md) is the current
platform roadmap. It includes W19, the central agent-first authoring and operation
goal from the [platform PRD](loom-platform-prd.md), with concrete delivery in the
[agent authoring plan](agent-authoring-plan.md). That track starts alongside S2c;
it is not deferred until the older coding phases are revisited.

The [embedded backlog](embedded-implementation-plan.md) and this document retain
historical delivery and regression requirements. The coding-specific
[PRD](product-requirements.md) inherits the platform's agent-authoring goal. Phase
completion statements below do not qualify new platform contracts or authoring tools.

Standalone status as of 2026-09-14: a built-in planner and local
workflow, without a required external control service. Repository-aware planning and
live OpenCode MCP calls are verified.
Worker-to-planner clarification is implemented and its deterministic regression tests
pass; live clarification remains unverified. Requirements are in the [PRD](product-requirements.md).
Initial objective clarification, operator-driven resumption, bounded automatic repair,
follow-up replanning, independent objective-level acceptance, and conservative
finding applicability checks are implemented. **Phase 3 is complete:** 235 deterministic
tests and both controlled live feedback fixtures passed. **Phase 4: reliability and
recovery is complete:** local command supervision, output bounds, capacity
reconciliation across forced-death cleanup, supervised validation/review job lifetimes, an
opt-in durable Mnesia store backend, reconstructing project supervisors from that durable
state after a full node restart, per-task restart reconciliation, reconciling an
in-flight objective-acceptance round, reconciling merge state and the `integrated`
dependency gate after a restart, and persisting reported costs across a full restart
(resume what's safe, escalate only what's genuinely uncertain, rather than halting the
whole project or resetting its accounting) are done — a full restart and a same-node
one_for_all restart converge on identical behavior, for every project regardless of
objective acceptance. The coordinator shutdown-signal stall and the `loom_task_tests`
flake, both previously open investigations, are root-caused and fixed. See
[validation history](../validation.md) for each change's evidence.

## Current delivery

| Area | Status |
| --- | --- |
| Markdown intake, initial planning, structural graph validation | Implemented |
| Local execution, five coding adapters, configurable worker models | Implemented |
| Optional Ollama structured planner and reviewer | Implemented; full local workflow attempted and did not pass — the installed local planner model does not reliably honor Ollama's JSON-schema-constrained output for Loom's planning schema (see validation history) |
| Dependencies, shared capacity, branches and worktrees | Implemented |
| Validation, review, retries, escalation, supervised/trusted merging | Implemented |
| CLI/TUI inspection and operator actions | Implemented |
| Complete initial cloud coding workflow | Live acceptance passed |
| Worker MCP tools, scope enforcement, questions and resumption | Implemented; live Claude and OpenCode tool calls passed |
| Repository-grounded planning and planner tool sessions | Implemented; Claude inspection through approved integration passed |
| Blocking worker questions routed to the planner | Implemented; deterministic regression tests passed, live clarification verified (2 of 3 real runs passed end to end; the third's failure was characterized, not a plumbing defect) |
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
| Per-task restart reconciliation (resume safe work, escalate uncertain work) | Implemented; deterministic tests plus an end-to-end clean/dirty-worktree boot check |
| Reconciling an in-flight objective-acceptance round after a restart | Implemented; deterministic tests, including a reconstructed-budget regression test |

“Implemented” identifies current code with component coverage, not a claim that every
provider or failure case has passed live acceptance. [Validation history](../validation.md)
is the single record of live results and their limits; [Testing](../../internal/testing.md) owns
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
  the same directory, confirm the project reconstructs with a live
  supervisor.
- [x] Reconcile live or uncertain executions before retrying — resuming
  interrupted work, not just halting it safely. `loom_task:init/1` can now
  resume a task directly at its own persisted status via gen_statem's
  `state_enter` (safe for every status except `running`, the only one where a
  coding agent was ever free to mutate the git worktree) instead of forcing
  it back through `created` -> `waiting_dependencies` like a fresh
  submission — no changes needed to the scheduler/review/repair/question/
  acceptance coordinators, which already react to a task's current status,
  not how it got there. New `loom_task_reconciliation` decides, per task,
  resume-verbatim vs (for `running` only) inspect the worktree: clean ->
  resume as `ready`, any commit/diff/inspection failure -> escalate to
  `escalated_for_human_review`, fail closed rather than open.
  `loom_project_coordinator`'s restart guard now resumes the whole project as
  `active` this way, falling back to the older `failed`/`interrupted` halt
  only if reconciliation itself fails — not because one task was unsafe.
  Verified end-to-end with real git repos: a clean-worktree restart comes
  back `ready` and redispatches; a dirty one escalates with the project
  still `active` and queryable. Only a reconciliation-level failure itself
  (a store error, not an individual task or round) keeps the pre-existing
  halt-and-preserve behavior.
- [x] Reconcile an in-flight objective-acceptance round after a restart. An
  assessor is read-only until its result is applied through the single,
  round-checked `acceptance_result/3` step, so an interrupted round left
  nothing uncertain beyond the per-task handling above — unlike a `running`
  task, no worktree inspection is needed. `initialize_project/3` no longer
  special-cases acceptance-enabled projects: every non-terminal project's
  stored status (`active`, `evaluating`, `escalated_for_human_review`) is
  left as found, and `loom_acceptance_coordinator`'s own unmodified
  `start_next/1` — already the generic "is there a round to run" check, not
  restart-specific — redispatches a fresh assessor for a resumed `evaluating`
  project with no acceptance-specific restart code at all. Fixed a related
  latent gap found while implementing this: `added_tasks`/`acceptance_added`
  (the repair- and acceptance-added-task budget counters) were plain
  in-process counters reset to 0 on every restart; a resumed project now
  reconstructs both from durable history (each task's `repair_history`, and
  the project's own acceptance `history`), so a restart can no longer grant
  extra task-budget headroom it wasn't configured with. Verified with
  deterministic tests, including one that reproduces the counter bug when
  the reconstruction is removed and confirms the fix closes it.
- [x] Reconcile merge state and the `integrated` dependency gate after a
  restart. Investigating "pending/failed approvals and interrupted merges"
  found two real, already-shipped bugs rather than a verification-only gap,
  both from the same cause: merge outcomes lived only in two gen_servers'
  in-memory state, never reconstructed from the durable `merges` records.
  (1) `loom_merge_coordinator`'s restart bootstrap re-derived "candidates"
  from every `completed` task with no memory of which were already merged,
  so a restart would re-attempt merging an already-integrated task (a real
  git backend treats this as a safe no-op, but Loom still wrote a duplicate
  `#merge{}` record and, for a supervised project, re-prompted the operator
  to approve a merge that already happened). (2) `loom_project_coordinator`'s
  `integrated` map (gating dependents when `dependency_gate => integrated`,
  set automatically whenever `merge_enabled` is true — not a rare opt-in)
  reset to `#{}` on every restart, which — once (1) is fixed and no longer
  papers over it by incidentally re-calling `mark_task_integrated/2` — would
  permanently strand a dependent of an already-merged task. Both had to land
  together. Fixed by reconstructing both from stored `#merge{}` records
  (`loom_merge_coordinator:reconcile_merge_state/2`,
  `loom_project_coordinator:reconcile_integrated/1`); a completed merge
  record always wins over any failed attempts for the same task. Verified
  with deterministic tests (including one exercising the interaction between
  both fixes), each confirmed to fail when its corresponding fix is reverted.
  Budget/cost durability across a full restart (`loom_capacity_manager`'s
  in-memory `costs`, a separate root cause — a global service, not
  per-project state) remains open, see below.
- [x] Persist reported costs so a full node restart can't silently reset a
  project's spent budget. `loom_capacity_manager` is a top-level service
  (survives a same-node project restart, since it's outside every project's
  `one_for_all` subtree) but its `costs` map had no durable backing, so a
  full node restart (the scenario the Mnesia + boot-reconstruction work
  added support for) reset it to zero. Fixed using a `cost_ledger` store
  table that already existed for exactly this purpose (added, unused, during
  the Mnesia backend work): `report_cost/2` now also appends a durable
  entry, and `init/1` reconstructs `costs` by summing the ledger per
  project. The budget limits themselves (`max_workers`, `global_budget`,
  `project_budgets`) remain static sysconfig, unaffected. Verified with a
  deterministic test, confirmed to fail with the fix reverted. Fixing this
  also surfaced (and fixed) a pre-existing test-isolation gap: several test
  fixtures called `loom_store:init()` without pinning the backend first,
  silently inheriting whatever backend an earlier-run module left set
  (`application:set_env` is process-global) — invisible until something
  read the store in aggregate, which nothing did before this change.
  `loom_store_ets:init/0` was also made destructive (clears existing tables
  rather than only creating missing ones), matching what every test author
  calling it already assumed and its own "no durability" contract; this
  does not apply to `loom_store_mnesia`, whose non-destructive `init/0` is
  the entire point of durability.
- [x] Fix the coordinator shutdown-signal stall. The original theory —
  `loom_acceptance_coordinator`/`loom_repair_coordinator`/`loom_question_coordinator`
  trap exits with no `handle_info` clause for an ordinary shutdown signal —
  is disproven: reading `gen_server`'s own source shows `{'EXIT', Parent,
  Reason}` is intercepted by the framework in `decode_msg/6` and passed
  directly to `terminate/2`, unconditionally, before `handle_info/2` is ever
  consulted; a prior attempted fix along that theory correctly showed no
  effect and was reverted. The real mechanism, confirmed by direct
  reproduction: `loom_acceptance_coordinator`'s and `loom_repair_coordinator`'s
  `terminate/2` (via `stop_job/1`) makes a best-effort, already-ignored-on-failure
  capacity release call using the default 5000ms `gen_server:call` timeout;
  if `loom_capacity_manager` is slow or unresponsive at that moment, this
  stalls for exactly that long before the surrounding `catch` swallows it.
  Suspending a live `loom_capacity_manager` via `sys:suspend/1` and timing
  the call reproduced the stall at ~5001ms every time; bounding the timeout
  to 1000ms (added as `loom_capacity_manager:cancel/2` and `release/2`)
  reproducibly cut it to ~1001ms. Safe to bound tightly, since a lease is
  released anyway by `loom_capacity_manager`'s own owner-death monitor once
  the process actually exits — this call was already a best-effort
  optimization, not the correctness guarantee. `loom_question_coordinator`
  does not share this code path (its `stop_job/1` never touches capacity) and
  was never actually affected, despite being grouped into the original
  theory. Verified with a dedicated regression test per affected coordinator,
  each confirmed to hang past EUnit's own default test timeout when the fix
  is reverted.
- [x] Investigate an intermittent stale read of `loom_task` store state
  immediately after a synchronous `mark_ready/1` call under full-suite load
  (`loom_task_tests`). Root-caused via `gen_statem`'s own source, not
  another guess: a `{call, From}` clause's own `{reply, From, ok}` action is
  sent *before* the new state's `enter` callback runs (documented OTP
  behavior with `state_enter` in `callback_mode/0`, not a Loom bug) — so
  `mark_ready/1` returning does not itself guarantee `persist_and_log/2` has
  run. This only affects test code that reads `loom_store` directly right
  after a synchronous transition call, bypassing `get_task/1`; no production
  code path does that (every production caller reacts to the async
  `{task_status, ...}` notification, which is correctly ordered after
  persist). Confirmed deterministically: temporarily widening the window
  with an artificial delay in `persist_and_log/2` reproduced both flaky
  tests' exact failures on every run; adding a `get_task/1` call (itself
  already a safe synchronization point, being a second call the process
  only dequeues after fully finishing the first transition) before the
  direct store read made both pass reliably even with that same artificial
  delay still in place. No production code changed.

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
