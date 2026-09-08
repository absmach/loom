> Historical bootstrap record, superseded on 2026-09-08 by the
> [Propeller integration plan](../implementation-plan.md). Status and environment claims below
> describe the original bootstrap; they are not new verification results.

# Loom — Implementation Plan (Bootstrap: MVP construction)

> This records bootstrap scope, sequencing, and implementation status. It is not an operator guide. For
> current behavior, start with the [documentation index](../../README.md).

## Context

The [PRD](prd-v0.3.md) (v0.3) defines Loom, an Erlang/OTP orchestrator that
coordinates many parallel coding-agent workers against dependency-aware task graphs, with human
involvement bookended to Objective Intake, Escalation, and Completion.

There is a bootstrap problem: Loom cannot orchestrate its own construction, because Loom doesn't exist
yet. This plan builds the MVP (§31) directly, by hand, in this session — the last piece of work this team
does the "old way" before Loom exists to take over.

Two scope decisions were confirmed with the user:
- **Build the full MVP stack before attempting a first end-to-end run** (not an incremental walking
  skeleton) — components are implemented in dependency order, but nothing is expected to run live until
  the final wiring phase.
- **Defer PostgreSQL.** It is not installed on this machine. Persistence is built behind a `loom_store`
  behaviour with an in-memory (ETS) implementation for the MVP construction; a Postgres-backed
  implementation and real crash recovery (§30) become their own follow-up milestone.
- **Keep the operator interface terminal-native and bounded.** The initial `loom tui` experience is a
  distinct `loom_tui` application in the existing umbrella and uses Loom's public API/event boundary.
  `loom_cli` remains the escript entrypoint. If operator needs later require a full multi-user or browser
  UI, that becomes a separate repository rather than growing the TUI into a second platform inside Loom.

Environment already confirmed: Erlang/OTP 28 installed (`erl`), git installed, Claude Code CLI installed
(`/home/user/.local/bin/claude`, v2.1.126) — used for the Planner and Review adapters, not the Worker
adapter. Postgres, Docker, Codex, Aider, and `opencode` are not installed (`opencode` install is part of
Phase 4). `rebar3` was bootstrapped into `~/.local/bin/rebar3` via the self-contained escript (no sudo
required).

## Architecture / Tech Choices

- **Build tool:** rebar3, bootstrapped via the self-contained escript rather than a system package, so
  it doesn't depend on distro package availability.
- **Layout:** rebar3 umbrella (`apps/*`), mirroring the PRD's layer/adapter boundaries so each is
  independently replaceable (§7, §19, §33):
  - `loom_core` — control plane: supervisors, Task state machine, ProjectCoordinator, Scheduler,
    Planner, ReviewCoordinator, MergeCoordinator, NotificationService, GlobalCapacityManager
  - `loom_store` — persistence behaviour + `loom_store_ets` implementation (Postgres later)
  - `loom_runtime` — execution runtime behaviour + `loom_runtime_local` (OS process via `open_port`)
  - `loom_adapters` — Worker/Planner/Review/Notification adapter behaviours + a concrete OpenCode
    Worker adapter (headless `opencode` CLI invocation) and Claude-Code-backed Planner/Review adapters
  - `loom_cli` — escript entrypoint and RPC transport (`loom submit`, `loom status`, `loom approve`,
    `loom tui`)
  - `loom_tui` — terminal state, rendering, navigation, and guarded operator actions; it remains a
    presentation client of public Loom APIs and does not inspect private ETS/process state
- **Test target:** a small scratch git repo under `test/fixtures/toy_repo` is created for exercising
  Repository Manager / Worker Execution — not Loom's own repo, to avoid meta-complexity on the first run.
- Every module gets unit tests (EUnit) as it's built, even though full live integration is deferred to
  the final phase — this is cheap and catches state-machine/logic bugs early without violating the
  "don't run end-to-end yet" preference.

## Phases

**Phase 0 — Scaffolding — DONE**
`git init`; bootstrap rebar3; `rebar3 new release loom` umbrella layout; `.gitignore`; base
`loom_sup` top-level supervisor stub (§26).

**Phase 1 — Domain model & store (§13, §28, §29) — DONE**
Records/types for Project, Task, Dependency, Execution, Review, Notification, Objective Document,
Event. `loom_store` behaviour (put/get/list/update, append_event) + `loom_store_ets`. 4 EUnit tests
passing (`apps/loom_store/test`).

**Phase 2 — Task state machine & project supervision (§26, §27) — DONE**
`loom_task` as `gen_statem` (WaitingDependencies → Ready → Running → Validating → Reviewing →
Completed, plus Failed/Cancelled/EscalatedForHumanReview). `loom_task_sup` (dynamic, unnamed — one per
project). `loom_project_coordinator` (dependency resolution → Ready, project completion). `loom_project_sup`.
10 EUnit tests passing (`apps/loom_core/test`).

Two implementation deviations worth knowing about, both driven by real `gen_statem` constraints hit
while building this:
- `Created`, `ValidationFailed`, and `RevisionRequired` are logged as audit events but are **not**
  visited as actual gen_statem states — a `state_enter` callback in OTP is only allowed to keep the
  current state (no `next_state`, no `next_event` action), so a state that exists purely to decide
  "which state next" doesn't fit that model. `Created` is logged inline in `init/1` before the machine
  starts in `WaitingDependencies`; `ValidationFailed`/`RevisionRequired` are logged inline by the
  transition that computes retry-vs-escalate, immediately before landing on `Ready` or
  `EscalatedForHumanReview`.
- `loom_project_coordinator`'s internal nudge to mark a task Ready (`loom_task:mark_ready_async/1`)
  is a cast, not the synchronous `loom_task:mark_ready/1` call external callers use. A coordinator
  calling synchronously back into a task process it owns, from inside its own `handle_info`, reliably
  wedged the coordinator under certain message interleavings — consistent with the "message passing,
  not synchronous callbacks between owned processes" principle already in PRD §33.

**Phase 3 — Repository Manager (§9, §14) — DONE**
`loom_repo_manager`: branch/worktree create, checkout, diff, commit collection, cleanup, via git CLI
shellouts. Exercised by EUnit against real scratch repositories created dynamically under `/tmp`
instead of a checked-in fixture repo; this keeps the tests hermetic while still driving actual Git
worktree operations.

**Phase 4 — Execution Runtime & Worker Adapter (§17–20) — DONE**
`loom_runtime` behaviour + `loom_runtime_local` provide local OS-process execution with unique execution
IDs, combined stdout/stderr capture, incremental log callbacks, cwd/environment control, structured exit
results, and timeouts. `loom_worker_adapter` + `loom_adapter_opencode` build and run headless OpenCode task
packages. `loom_worker_sup` dynamically owns cancellable workers, which report completion back to their
scheduler. The concrete adapter is tested through its configurable command boundary; installing and
authenticating the external `opencode` executable remains part of the Phase 13 live-run setup.

**Phase 5 — Scheduler & Capacity Manager (§15, §16) — DONE**
`loom_scheduler` subscribes to per-project task-state events, deduplicates runnable notifications,
requests global capacity, prepares worktrees, launches supervised adapter workers, records execution
results, advances Task state, and releases leases. `loom_capacity_manager` enforces the global worker
cap, priority ordering within a project, round-robin fairness across projects, backpressure queues,
queued-request cancellation, owner monitoring, and project/global cost-budget admission checks. The
scheduler is present under each ProjectSupervisor and is explicitly enabled when project execution is
configured, keeping construction-phase coordinator tests deterministic.

**Phase 6 — Planner (§10, §12) — DONE**
`loom_objective` parses and validates the semi-structured Markdown Objective Document, including
constraints, non-goals, optional suggested decomposition, project acceptance criteria, requester, and
autonomy level. `loom_planner_adapter` + `loom_planner_adapter_claude` invoke Claude Code non-interactively
with an OTP-native JSON Schema contract and no code-execution tools. `loom_planner` validates task schema,
IDs, dependency references, acyclicity, priorities, and task-count feasibility; creates globally qualified
Task IDs with inherited project policy; emits intake/plan audit events; and materializes the graph as live
Task processes under a ProjectSupervisor. The adapter command boundary is unit-tested without spending a
live model call; authenticated Claude execution remains part of the Phase 13 end-to-end run.

**Phase 7 — Validation (§22) — DONE**
`loom_validation` executes ordered build/test/lint/static-analysis command specifications through the
configured runtime in the task worktree. It supports per-command timeout/environment settings,
fail-fast or collect-all behavior, and structured command/output/duration results. Task records retain
validation history; `ValidationSucceeded` / `ValidationFailed` events include result details; success
advances to Reviewing while failure applies the existing retry/escalation policy. When enabled per
project, `loom_scheduler` launches validation in monitored processes after worker completion so long
validation runs do not block scheduling other tasks.

**Phase 8 — Review (§6, §23) — DONE**
`loom_review_adapter` + `loom_review_adapter_claude` provide an independent, read-only Claude reviewer
with structured Accept / Reject / Revision Required output. `loom_review_coordinator` runs reviews in
monitored processes, supplies task/validation/diff/commit context, validates adapter output again inside
the control plane, persists Review records and Task review history, and maps verdicts into Task state.
Revision cycles use the shared Retry Policy and escalate when exhausted; adapter failures become
revision requests rather than silent acceptance. Review acceptance completes a Task under both autonomy
levels: per PRD §6/§24, the Supervised human approval gate belongs to Merge Coordinator and is implemented
in Phase 9, while Trusted merge proceeds automatically.

**Phase 9 — Merge Coordinator (§24) — DONE**
`loom_merge_coordinator` owns deterministic dependency-aware integration after accepted review. Trusted
projects merge automatically; Supervised projects persist the candidate and emit an approval-required
event until an identified human approves it. Merge-enabled projects gate dependent tasks on successful
integration, preventing work from starting against a stale target branch, and only complete after every
task is merged. `loom_merge_git` rebases candidate worktrees, performs no-fast-forward integration into
the configured target branch, records the resulting commit, and classifies and aborts rebase/merge
conflicts. Every attempt persists a Merge record and audit event; failed attempts remain explicitly
retryable.

**Phase 10 — Notification (§25) — DONE**
`loom_notification_adapter` defines the delivery boundary and `loom_notification_adapter_log` provides
the MVP CLI/log destination. `loom_notification_service` receives ProjectCompleted and
EscalatedForHumanReview publications, builds a durable report from project, task, merge, and event
history, routes it to the requesting team, and persists delivered or failed Notification records with
matching audit events. Reports include the objective, integrated branches, task execution/validation/
review histories, elapsed time, explicit cost-data availability, and escalation resolution state.
Adapter crashes and invalid responses are contained as failed deliveries. Event publishers remain safe
before the service is placed in the final top-level supervision tree in Phase 12.

**Phase 11 — CLI (§31) — DONE**
The `loom_cli` umbrella application builds `_build/default/bin/loom` with `submit <objective.md>`,
`status <project-id>`, `approve <task-id>`, and `projects` commands, concise human-readable output,
operator identity on approvals, usage/help text, and conventional exit codes. Its backend behaviour keeps
command handling independently testable; the production backend uses distributed Erlang RPC so each
invocation talks to the long-running Loom node rather than creating disposable in-memory state. Local
node/cookie defaults match the release and can be overridden with `LOOM_NODE`, `LOOM_COOKIE`, and
`LOOM_APPROVED_BY`. Phase 12 supplies and supervises the server-side `loom_api` endpoint.

**Phase 12 — Top-level wiring (§26) — DONE**
`loom_sup` now owns the global CapacityManager, NotificationService, registered Planner, and dynamic
ProjectSupervisor supervisor. Each submitted project runs under its own seven-child supervision tree:
TaskSupervisor, RepositoryManager, WorkerSupervisor, ProjectCoordinator, Scheduler, ReviewCoordinator,
and MergeCoordinator. The server-side `loom_api` connects CLI RPC calls to objective submission, durable
status/project queries, and supervised approvals. An integrated test exercises the assembled tree from
submission through completion notification and verifies the exact global and per-project topology.

**Phase 13 — First end-to-end run (verification)**
Write a small Objective Document against `test/fixtures/toy_repo`, run `loom submit`, and walk it
through Planner → Scheduler → Worker → Validation → Review → (Supervised) manual approve → Merge →
Notification. This is the first and only live run in this plan — everything before it is unit-tested
in isolation per phase.

**Phase 14 — Terminal UI (`loom tui`) — IMPLEMENTED; live objective acceptance follows Phase 13**
The optional, single-user operations interface is implemented as the `loom_tui` Erlang application in
the existing umbrella. `loom_cli` dispatches the `loom tui` command and its `loom_tui_rpc` adapter
implements the TUI-owned backend contract using the existing RPC transport. The TUI exposes the tested
control-plane lifecycle rather than defining one; its final live objective acceptance remains coupled to
the deliberately deferred Phase 13 run.

1. **Operational API boundary** — extend `loom_api`, `loom_cli_backend`, and `loom_cli_rpc` with stable,
   presentation-neutral snapshots for overview, project, task, execution, attention, capacity, and recent
   events. Add state-dependent actions for cancellation and escalation resolution alongside the existing
   merge approval. The TUI must not query `loom_store` directly or inspect private OTP process state.
2. **Execution observability** — persist or expose execution identity, attempt, adapter/model, runtime
   placement, lifecycle timestamps, transition/queue reason, branch/worktree/commit metadata, log
   reference, outcome, and usage/cost when available. Keep durable events, potentially large logs,
   aggregate metrics, and ephemeral heartbeats as distinct data classes.
3. **Terminal foundation** — add the `loom_tui` umbrella application with a small pure state/update/render
   core, terminal setup and restoration, keyboard input, refresh scheduling, resize handling, bounded
   output, and a one-shot overview fallback for non-TTY output. It is a library application used by
   `loom_cli`, not a second service, runtime, or authentication layer.
4. **Operator views** — implement Overview, Project, and Task/Execution Inspector views. Put the attention
   queue first; render task dependencies as an indented list; show active execution placement and elapsed
   time; and explain every waiting, denied, retrying, or failed state in plain language. Add log tailing and
   execution-history inspection without loading unbounded output into the renderer.
5. **Guarded actions** — support approve merge, cancel execution, retry escalation, and abandon escalation
   only where the state machine permits them. Show the target and consequences before destructive or
   irreversible actions, and record operator identity/reason through the existing audit event model.
6. **Verification** — unit-test update/render logic at fixed terminal sizes, API/RPC failure states,
   reconnect/refresh behavior, action availability, dependency rendering, log truncation, resize, terminal
   restoration, and non-TTY behavior. Exercise `loom tui` against the toy-repository end-to-end fixture.

The explicit stopping rule for this phase is important: no login/user administration, browser delivery,
graphical DAG editor, general settings console, or project-management suite. If those become necessary,
design a separate UI repository against Loom's public API and event model.

## Deferred (explicitly out of scope for this plan)

- PostgreSQL-backed `loom_store` implementation and crash recovery reconciliation (§29–30)
- Codex/Aider adapters, Trusted-by-default autonomy, Slack/email notifications (§32)
- Docker/K8s/Propeller execution runtimes (§20, §32)
- Multi-user/browser operations UI; if required, it is a separate repository rather than an extension of
  `loom tui`

## Verification

- `rebar3 eunit` across all apps after each phase — state machine transitions, capacity arbitration,
  dependency resolution, DAG validation logic.
- After Phase 3: `rebar3 eunit` passes with 18 tests, including real Git worktree coverage for
  `loom_repo_manager`.
- After Phase 4: `rebar3 eunit` passes with 30 tests, covering runtime output streaming, timeout and
  process results, adapter task packages, worker result collection, and cancellation.
- After Phase 5: `rebar3 eunit` passes with 36 tests, including capacity fairness/budgets, scheduler
  queueing, duplicate-ready suppression, worker-result lifecycle, and capacity release.
- After Phase 6: `rebar3 eunit` passes with 52 tests, covering Objective Document parsing, Claude
  structured-output decoding, DAG/schema validation, resource limits, policy inheritance, audit events,
  and live Task-process materialization. The suite also passes twice consecutively with hermetic Git
  fixture paths.
- After Phase 7: `rebar3 eunit` passes with 58 tests, covering validation ordering, fail-fast and
  collect-all modes, structured history/events, retry transitions, and asynchronous scheduler
  integration.
- After Phase 8: `rebar3 eunit` passes with 68 tests, covering Claude review envelopes/prompts,
  core-side review schema checks, persistent review records/history, all three verdict transitions,
  and retry exhaustion into human escalation. The suite passes twice consecutively.
- After Phase 9: `rebar3 eunit` passes with 74 tests, covering Trusted automatic integration,
  Supervised approval, dependency-aware ordering, persistent conflict/retry state, real Git merge
  commits, and rebase-conflict cleanup.
- After Phase 10: `rebar3 eunit` passes with 80 tests, covering completion and escalation triggers,
  report assembly and routing, durable delivery failure auditing, and CLI/log summary formatting.
- After Phase 11: `rebar3 eunit` passes with 86 tests, covering all commands, objective-file intake,
  formatting, approval identity, usage errors, and missing-file handling. `rebar3 escriptize` produces
  an executable whose packaged help and unavailable-service paths are smoke-tested directly.
- After Phase 12: `rebar3 eunit` passes twice consecutively with 88 tests. The added integration coverage
  verifies the exact top-level and per-project supervision trees, API submission and status queries,
  Supervised approval, merge completion, notification delivery, project listing, and missing entities.
- After Phase 14 implementation: `rebar3 eunit` passes with 101 tests. New coverage verifies durable
  execution identity/timing/placement, completion and crash cleanup, capacity-safe cancellation, API
  attention and escalation actions, non-TTY snapshots, terminal-output sanitization, view navigation,
  and confirmation-gated actions.
- `rebar3 release` successfully assembles all seven OTP applications into the `loom-0.1.0` release.
- Phase 13's manual end-to-end run against the toy fixture repo is the acceptance check for this plan:
  a real Objective Document should produce a merged branch and a completion notification without
  further human input beyond the one Supervised approval action.
- Phase 14 acceptance: `loom tui` presents the same project lifecycle through public APIs, identifies all
  operator attention items and active execution locations, explains non-running states, safely performs
  the four scoped actions, survives disconnect/resize/exit without leaving the terminal corrupted, and
  does not alter the autonomous workflow when it is not running.
