# Product Requirements Document (PRD)

> This is a target-product design document. Some described capabilities are not implemented yet. For
> current behavior, start with the [documentation index](../README.md) and
> [architecture guide](../architecture.md).

# Loom

**Version:** 0.5

**Status:** Standalone Erlang product — original built-in planning and local execution architecture restored.

**Updated:** 2026-09-09

The active implementation target is one complete standalone Loom: built-in planning, local workers,
validation, review, approval and merge. First prove the local workflow, then add bounded replanning and
reliable persistence/recovery. The [implementation checklist](implementation-plan.md) distinguishes
implemented components from unverified live behavior. External planning services and execution platforms
are not dependencies or planned migration destinations. Sandboxing and multiple machines are considered
only when concrete requirements arise.

---

# 1. Vision

Loom is an **Erlang/OTP orchestration engine for collaborative software engineering** — an **AI Coding Agent Factory**.

It coordinates multiple independent coding agents to solve a single software engineering objective by decomposing it into dependency-aware tasks that can execute safely in parallel.

Loom does **not** generate code.

Loom manages work.

The coding agents generate code.

Think of Loom as an engineering manager coordinating a team of AI software engineers — one a small human team can point at a problem and walk away from until it's done.

**Human involvement is bookended, not continuous.** Humans define the objective once, and are notified once at completion (or on escalation). Everything in between runs unattended.

**Engineering throughput is decoupled from headcount.** This is not "8 employees now share 1 coding session instead of 8." A task graph with 40 independent tasks can run 40 agents in parallel — bounded by the graph's width and the capacity budget (§16), not by the number of people in the room. The team's role shifts from *writing code* to *defining objectives and reviewing outcomes*. A team of 8 that used to run 8 agents can run 80, or 8, or 1 — whatever the objective and budget justify.

---

# 2. Problem Statement

Current coding agents are excellent individual developers but poor engineering organizations.

Today, an 8-person engineering team each runs their own isolated Claude Code session against the same codebase. This does not scale with headcount:

- no coordination between sessions
- duplicated or conflicting work
- no shared dependency graph
- no shared review or integration discipline
- adding more engineers adds more manual coordination overhead, not more throughput
- execution parallelism is capped at one agent per person, when the real constraint should be the task graph's width and the infrastructure/cost budget — not headcount

When given a large objective, individual agents typically:

- work sequentially
- modify many unrelated files
- lack explicit dependency management
- cannot coordinate with other agents
- have no understanding of project-wide scheduling
- cannot safely parallelize work
- cannot supervise long-running engineering workflows

Human engineering teams solve these problems through:

- task decomposition
- ownership
- dependency management
- code reviews
- integration
- project management

Loom brings these engineering practices to AI-driven software development — replacing "8 people, 8 isolated coding sessions" with one coordinated factory whose agent count scales independently of team size.

---

# 3. Goals

Loom shall:

- decompose large engineering objectives into tasks
- build a dependency graph (DAG)
- execute independent tasks in parallel
- isolate every worker
- coordinate heterogeneous coding agents
- validate results
- review results
- integrate accepted changes
- recover from failures
- resume after restart
- minimize human involvement to defined touchpoints (§5)
- support multiple concurrent objectives from multiple requesters sharing one worker pool
- scale concurrent agent count independently of team headcount, bounded only by task graph width and capacity budget (§16)
- notify stakeholders automatically on completion or escalation
- attribute work and cost to the requesting team member
- give an operator an optional terminal view of attention items, active work, execution placement, and
  failure causes without requiring continuous supervision

---

# 4. Non-Goals

Loom is NOT:

- a coding assistant
- an LLM framework
- a prompt library
- a model provider
- a replacement for Git
- a replacement for CI/CD
- a replacement for human product or business decisions
- an authentication / access-control platform (see Future Roadmap, §32)
- a general-purpose project-management interface
- a multi-user web administration console

Loom orchestrates work.

---

# 5. Human Touchpoints

Loom defines exactly three points where humans are expected to be involved:

1. **Objective Intake** — the team and an LLM converge on an Objective Document together (§10). One shared session, not eight individual ones.
2. **Escalation** *(rare)* — only when the autonomous loop cannot resolve a task within its Retry Policy (§13, §23).
3. **Completion Verification** — Loom notifies the requester(s) once a Project reaches `Completed`, with a full summary for sign-off (§25).

Everything between touchpoint 1 and touchpoint 3 runs without human involvement, subject to the project's Autonomy Level (§6).

---

# 6. Autonomy Levels

A Project (or the system default) carries an Autonomy Level:

- **Supervised** — Review may run automatically, but Merge always waits for one human approval action. Safe default while trust in the Review Adapter is being established.
- **Trusted** — Review and Merge both run automatically. Humans are notified only at Completion or Escalation.

Default for MVP: **Supervised**. Keep supervised approval as the default; trusted operation remains an explicit operator choice.

Escalation (touchpoint 2) fires regardless of Autonomy Level whenever a task's Retry Policy is exhausted — autonomy affects how much a human has to *approve*, never whether they get *alerted* to something broken.

---

# 7. Architectural Philosophy

Loom contains three cooperating areas within one standalone application.

## Layer 1 — Control Plane

Implemented in Erlang/OTP.

Responsible for:

- planning
- scheduling
- orchestration
- supervision
- workflow
- state machines

## Layer 2 — Execution Runtime

Responsible for:

- launching workers
- process lifecycle
- resource allocation
- workspace preparation
- log streaming
- cancellation
- execution monitoring

The active backend launches local OS processes through Erlang's `open_port`. Keep the existing internal
runtime behaviour; there is no separate execution platform to deploy. Sandboxing is outside the current
implementation phases.

## Layer 3 — Workers

Workers perform implementation.

Examples:

- OpenCode
- Claude Code
- Codex
- Antigravity CLI
- Mistral Vibe
- Future coding agents

Workers are interchangeable.

## Operator Interface

The three execution layers remain operable without a user interface. Loom additionally provides an
optional, single-user terminal interface through `loom tui` for observation and the existing human
touchpoints.

The TUI is part of the `loom_cli` Erlang application. It is a client of Loom's public query, action, and
event interfaces; it must not read ETS tables, inspect private process state, or participate in workflow
decisions. This preserves the same boundary used by non-interactive CLI commands and leaves the control
plane independently operable.

The TUI is deliberately bounded. If operator needs grow into a multi-user interface, browser access,
rich graphical analysis, identity administration, or a broader management product, that interface will
be designed as a separate application in a separate repository. Loom will expose the same stable API and
event model to it rather than expanding the Erlang TUI into a web platform.

---

# 8. Fundamental Execution Model

The fundamental execution unit is **NOT the coding agent.**

The fundamental execution unit is:

**Task → Git Worktree → Worker Execution**

A worker never owns the repository.

A worker owns a temporary isolated Git worktree.

---

# 9. Git Worktree Architecture

Parallel software engineering is impossible without filesystem isolation.

Every task receives:

- dedicated Git branch
- dedicated Git worktree
- dedicated execution directory

Example:

repository/

.git/

worktrees/

task-auth/

task-tests/

task-ui/

task-docs/

Every worker edits only its own worktree.

Workers never share writable files.

This allows multiple coding agents to work safely in parallel.

---

# 10. Objective Intake (Collaborative Drafting)

Before Loom's autonomous loop begins, the human team and an LLM (e.g. Claude) collaborate synchronously — one shared session, replacing the status quo of each engineer running an individual coding session — to converge on a well-specified engineering objective.

This phase is **outside Loom's OTP control plane.** Loom does not manage the conversation; it consumes its output.

**Input:** team discussion, requirements, constraints.

**Output:** an **Objective Document** — semi-structured Markdown, human-authored in feel but parseable by the Planner. Minimum contents:

- Objective statement
- Constraints (tech stack, performance, security)
- Non-goals
- Suggested decomposition *(optional — Planner may revise or discard)*
- Acceptance criteria at the project level
- Requested By (individual or team — drives Notification routing and cost attribution)
- Autonomy Level *(optional override of the system default, §6)*

**Handoff:** the Objective Document is submitted to Loom as a new Project via CLI (§31). This is Human Touchpoint #1. No further human authoring of the objective itself is required afterward.

---

# 11. Project Lifecycle

Objective Intake

↓

Planner

↓

Task Graph

↓

Scheduler

↓

Repository Manager

↓

Worker Execution

↓

Validation

↓

Review

↓

Merge

↓

Notification

↓

Project Completed

---

# 12. Planner

Input:

Objective Document (§10).

Output:

Dependency-aware task graph.

Example:

Task A

Database schema

Task B

Authentication API

Task C

Frontend

Task D

Tests

Task E

Documentation

Dependencies:

A → B

B → C

B → D

E independent

The Planner is a Loom-owned OTP process wrapping a **Planner Adapter** — the same adapter pattern as Workers (§19). The LLM proposes or refines the DAG. The current implementation validates task fields, unique identifiers, dependency references, acyclicity and the task-count limit, then materializes project/task state. Durable persistence remains unfinished. The scheduler controls when eligible tasks can execute within available capacity.

If the Objective Document already contains a "Suggested decomposition," the Planner Adapter refines it rather than generating from scratch.

The planner decides what work is needed and how tasks depend on one another. Workers perform the
implementation; the scheduler dispatches eligible tasks.

The current implementation performs one initial decomposition. A bounded plan–execute–observe–replan
loop inside Loom is required follow-up work; task-level retries do not implement that loop.

Loom currently supplies the objective to the planner without gathering repository context, and the
default Claude planner invocation disables tools. Structural graph validation does not establish
technical soundness or coverage of the objective. Task outcomes do not currently trigger replanning.

Required follow-up work, **not yet implemented**:

- Supply bounded repository context, including the baseline revision, relevant code/interfaces, tests and project instructions, for initial planning and subsequent decisions.
- Observe structured task outcomes and validation/review feedback; decide whether the plan remains valid, needs repair or needs additional work.
- Evaluate objective-level acceptance criteria against results and repository state. Successful individual tasks alone do not establish that the objective is satisfied; missing evidence or unmet criteria require follow-up work or explicit escalation.
- Bound planning and repair attempts, preserve started executions and completed history, and validate graph changes while enforcing budget, capacity and approval rules. Planner completion decisions cannot bypass required validation, review or operator approval.

The [implementation plan](implementation-plan.md#phase-3--close-the-loop-with-the-built-in-planner-not-done)
tracks these requirements and their acceptance checks. They remain part of the built-in Erlang planner.

## Agent communication through MCP

**Decision:** Use MCP as the agent-facing communication interface to Loom. **Status: first worker slice implemented.**
The standalone deployment provides an MCP 2025-11-25 stdio bridge, four scoped tools, shared ETS records
and operator question/blocker resolution. OpenCode discovery and live Claude communication passed.
Planner-side context investigation and bounded replanning remain unfinished.

The [MCP server guide](mcp-servers.md) documents the implemented contracts, per-execution scope,
finding provenance, clarification lifecycle and acceptance tests, and separates remaining work.

Initial operations:

| Operation | Purpose |
| --- | --- |
| Read context | Retrieve relevant decisions, findings, predecessor results and resolved clarification requests |
| Publish finding | Record a discovery with its source and applicable repository revision |
| Ask a question | Request clarification from the planner or operator |
| Report a blocker | Record why a task cannot proceed and route it for resolution |

The agent adapter must configure the MCP connection and permitted tools at launch. Tool definitions
provide names, descriptions and argument schemas; session instructions explain when agents should use
them. This now exists for OpenCode and Claude workers; planning sessions that need shared context
still require their own authorized scope and bounded tool loop.

Loom associates requests with the authorized project, task and execution and validates their scope.
It owns the shared records and routes findings, questions and blockers. Requests requiring later input
return a pending identifier whose resolution can be retrieved through context reads or supplied in a
subsequent session. MCP tool availability alone does not deliver unsolicited messages to a running agent.
Loom must enforce blocking states and approval rules independently of model adherence to instructions.

---

# 13. Task Graph

Tasks form a DAG.

Each task contains:

Task ID

Title

Description

Acceptance Criteria

Dependencies

Priority

Expected Files

Worker Type

Timeout

Retry Policy

Base Commit

Branch

Worktree

Execution History

Status

Requested By *(inherited from Project)*

Autonomy Level *(inherited from Project unless overridden)*

---

# 14. Repository Manager

Repository Manager owns all Git operations.

Responsibilities:

- create branches
- create worktrees
- checkout commits
- prepare workspace
- inspect diffs
- collect commits
- cleanup worktrees
- prepare merge candidates

Workers never manipulate repository topology.

---

# 15. Scheduler

Scheduler continuously evaluates:

Which tasks are runnable?

Runnable means:

- dependencies satisfied
- worker available
- resources available
- project active
- no scheduling restrictions
- capacity granted by the GlobalCapacityManager (§16)

Scheduler submits runnable tasks to the execution runtime.

Scheduler never executes code itself.

Scheduler operates per-project; it defers admission control to the system-wide GlobalCapacityManager (§16) when multiple projects are active simultaneously.

---

# 16. Capacity Management (Multi-Project)

With up to 8 engineers potentially submitting objectives concurrently, Loom arbitrates one shared worker pool across many simultaneous Projects.

Worker pool size is **not** headcount-bound. A single Objective Document with a wide task graph can legitimately demand dozens of concurrent agents; a team of 8 is not a ceiling of 8 workers. The only real limits are:

- task graph width (how many tasks are simultaneously runnable — a structural property of the DAG, not of the team)
- execution runtime capacity (how many local worker processes the host can run within configured limits)
- cost budget (token / API spend ceilings)

**GlobalCapacityManager** responsibilities:

- enforce max concurrent workers system-wide, sized to infrastructure and budget — not to team size
- fair-share or priority allocation across projects/requesters
- enforce cost budgets (token / API spend ceilings), per-project and system-wide
- backpressure: queue tasks when capacity is exhausted rather than overcommitting

Project-level Schedulers request capacity from the GlobalCapacityManager; it grants, denies, or queues each request.

---

# 17. Worker Execution

Workers are external operating system processes.

Loom never embeds an LLM.

Execution lifecycle:

Task Ready

↓

Create Worktree

↓

Prepare Task Package

↓

Launch Worker

↓

Stream Logs

↓

Worker Exits

↓

Collect Results

↓

Validation

↓

Review

---

# 18. Worker Package

Before execution Loom prepares a complete task package.

It contains:

- task description
- project context
- acceptance criteria
- repository path
- worktree path
- branch
- base commit
- expected files
- coding guidelines
- validation commands
- completion requirements

Workers should never need to infer project structure from scratch.

---

# 19. Worker Adapter

Every coding system is hidden behind an adapter.

Responsibilities:

- build prompts
- launch process
- stream logs
- enforce timeout
- cancel execution
- collect Git metadata
- produce execution result

Implemented worker adapters: OpenCode, Claude Code, Codex, Antigravity CLI (`agy`) and Mistral Vibe
(`vibe`). Select the adapter and model in project configuration. They share task prompts and local runtime
handling; CLI-specific arguments and tool permissions remain adapter/provider concerns. Adapter contract
tests are distinct from live provider acceptance.

Planning and review use Claude by default; optional Ollama structured generation requires an explicit
model selection. Full coding acceptance uses cloud-backed Claude Code and Codex on scratch repositories.
Local inference is limited to optional super-light connectivity probes for this PC; no Qwen tests.
See [Running Loom](../operators/running-loom.md#coding-bot-selection) for configuration.

Additional adapters must require no changes to Loom core.

Planner (§12), Review (§23), and Notification (§25) each follow this same adapter pattern. Loom core is agent-agnostic on every axis — not just for coding.

---

# 20. Execution Runtime

Loom starts workers as local OS processes through `loom_runtime_local`, using Erlang's `open_port`.
The runtime supplies arguments, environment and working directory, collects output and exit status, and
handles timeouts. Scheduling and execution tracking remain inside Loom.

Git worktrees keep task changes separate. Local process execution is not sandboxed. Reliable descendant
termination, bounded output retention and restart reconciliation must be verified as part of the
standalone reliability phase.

---

# 21. Execution Result

Minimum execution output:

Execution ID

Exit Status

Commit SHA

Changed Files

Created Files

Deleted Files

Execution Logs

Summary

Errors

Warnings

Validation Commands

Execution Duration

---

# 22. Validation

Validation is deterministic.

Typical steps:

- build
- tests
- lint
- formatting
- static analysis

By default, Loom triggers validation itself, running these commands through the execution runtime immediately after a worker's branch is pushed. Teams that already run external CI (GitHub Actions, etc.) may instead point Loom at it — Loom polls or receives a webhook for the result. Either path produces the same `ValidationSucceeded` / `ValidationFailed` event; the Task State Machine (§27) does not distinguish the source.

Failure returns the task to `Ready` (retry) or to Replanning if repeated failures suggest the task itself is misscoped.

---

# 23. Review

Review decides: **Accept / Reject / Revision Required.**

1. Validation (§22) succeeds, triggered automatically.
2. **ReviewCoordinator** dispatches the diff to a **Review Adapter** — structurally identical to a Worker Adapter (§19), but its output is a verdict and structured feedback, not code. Default configuration uses a different model/persona than the Worker that authored the code, to reduce self-grading bias; this is configurable.
3. Verdict maps onto the Task State Machine (§27):
   - Accept → `Reviewing → Completed` (Supervised: still waits for human approval before Merge; Trusted: proceeds straight to Merge Coordinator)
   - Revision Required → `Reviewing → RevisionRequired → Ready`, with feedback attached to the task package for the next run
   - Reject → `Reviewing → Failed`
4. **Escalation:** each task's Retry Policy (§13) caps autonomous revision cycles. After N failed validation/review cycles, the task transitions to `EscalatedForHumanReview` (§27) instead of retrying indefinitely — surfaced via Notification (§25), never silently retried forever.

Review may be AI, Human, or Hybrid; the default autonomous path above is AI with a human safety valve via Autonomy Level and Escalation.

---

# 24. Merge Coordinator

Workers never merge.

Merge Coordinator owns integration.

Responsibilities:

- merge ordering
- rebasing
- conflict detection
- integration
- merge history

At Autonomy Level **Trusted**, merge proceeds automatically once Review accepts.

At Autonomy Level **Supervised**, Merge Coordinator holds the candidate and waits for one human approval action.

Workers only produce candidate branches.

---

# 25. Notification & Reporting

Loom notifies the requesting team, not just logs and moves on.

Fires on:

- `ProjectCompleted` (Human Touchpoint #3)
- `EscalatedForHumanReview` (Human Touchpoint #2)
- `ProjectFailed` *(optional, unrecoverable failure)*

Content:

- objective summary
- list of merged branches / PRs
- execution history per task
- cost and time spent
- any escalations raised and how they were resolved

Delivery goes through a **Notification Adapter** — same pattern as Worker/Planner/Review adapters. MVP ships a CLI/log adapter; Slack and email are roadmap (§32).

---

# 26. OTP Architecture

LoomSupervisor

├── GlobalCapacityManager

├── NotificationService

├── ProjectSupervisor *(one per active Project)*

│   ├── ProjectCoordinator

│   ├── Scheduler

│   ├── RepositoryManager

│   ├── WorkerSupervisor

│   ├── ReviewCoordinator

│   ├── MergeCoordinator

│   └── TaskSupervisor

TaskSupervisor dynamically owns one Task process for every task.

---

# 27. Task State Machine

Created

↓

WaitingDependencies

↓

Ready

↓

Running

↓

Validating

↓

Reviewing

↓

Completed

Alternative transitions:

Running → Failed

Running → Cancelled

Reviewing → RevisionRequired → Ready

ValidationFailed → Ready

RevisionRequired/ValidationFailed, after Retry Policy exhausted → **EscalatedForHumanReview**

EscalatedForHumanReview → Ready *(human resolves, retry)* or Failed *(human abandons)*

---

# 28. Event Model

Everything is event-driven.

Examples:

ObjectiveIntakeSubmitted

ProjectCreated

PlanValidated

TaskCreated

TaskReady

CapacityGranted

CapacityQueued

TaskStarted

TaskCompleted

TaskFailed

ValidationSucceeded

ValidationFailed

ReviewAccepted

ReviewRejected

RevisionRequired

EscalatedForHumanReview

MergeCompleted

NotificationSent

ProjectCompleted

Events are immutable.

---

# 29. Persistence

OTP processes are not durable storage.

Database stores:

Projects

Objective Documents

Tasks

Dependencies

Executions

Reviews

Validation Results

Merge History

Notifications

Cost / Capacity Ledger

Events

OTP reconstructs runtime state from persistence after restart.

---

# 30. Recovery

If Loom crashes:

restart supervisors

restore projects

restore task graph

query execution runtime

reconcile running executions

resume scheduling

restore capacity ledger and in-flight notifications

No engineering work should be lost because the orchestrator restarted.

---

# 31. Initial MVP

## Terminal UI (`loom tui`)

The MVP includes an optional terminal operations view for the single operator running Loom. It does not
change Loom's bookended human-involvement model (§5): its primary job is to surface the few situations
that need attention and make autonomous activity explainable when the operator chooses to inspect it.

The TUI must answer four questions quickly:

1. Does Loom need operator attention?
2. What work is running now?
3. Why is a project or task waiting, retrying, or failing?
4. Which worker is executing each task, where is it running, and what has it produced?

The initial interaction model has three primary views:

- **Overview** — system health, attention queue, active projects, global capacity, queued work, active
  executions, and recent events.
- **Project** — objective summary, progress by state, dependency-aware task list, elapsed time, capacity
  and cost when available, and project event history. A waiting task always shows a reason, such as an
  unmet dependency, capacity queue, budget denial, retry delay, or pending merge approval.
- **Task / Execution Inspector** — task package, current state and attempt, worker adapter and model,
  runtime location, execution ID, start time and duration, branch/worktree/commit, live or retained logs,
  changed-file summary, validation results, review feedback, merge state, and prior attempts.

The dependency graph is represented initially as a compact indented list. A graphical DAG editor or
general project-planning surface is not part of the TUI.

Operator actions are state-dependent and intentionally narrow:

- approve a supervised merge
- cancel an active execution
- retry or abandon an escalated task
- inspect the evidence supporting those decisions

The TUI refreshes live while connected, restores the terminal on normal exit or failure, handles terminal
resize, and emits a one-shot overview using ordinary CLI output when no TTY is available. Status is never
communicated by color alone.

To support both the TUI and future operational clients, Loom gathers the following for each execution
where the runtime or adapter can provide it:

- project ID, task ID, execution ID, and attempt number
- worker adapter, model, runtime backend, host/node, and process/container identifier
- queued, started, heartbeat, and finished timestamps
- current state, transition reason, exit status, timeout, and cancellation reason
- branch, worktree, base commit, result commit, and changed-file summary
- log reference, validation results, review result, and merge result
- token usage, estimated cost, and resource usage when available

Durable domain events remain the source of workflow history. Execution logs are retained separately from
events, metrics are derived as aggregates, and heartbeats represent ephemeral live presence. In
particular, transition timestamps and reasons, attempt numbers, execution identity, placement, and cost
must be captured when they occur because they cannot be reconstructed reliably later.

## MVP scope

The MVP includes:

- Erlang/OTP control plane, including GlobalCapacityManager and NotificationService
- Local execution runtime
- Git worktree management
- Objective Intake flow (CLI-submitted, semi-structured Markdown)
- Planner (LLM-backed, adapter pattern)
- DAG scheduler
- Coding worker adapters for OpenCode, Claude Code, Codex, Antigravity CLI and Mistral Vibe
- Validation pipeline (local commands)
- Review Adapter (AI, single default model)
- Autonomy Level: **Supervised only** for MVP — merge approval stays manual; Trusted is roadmap
- Notification: CLI/log summary at completion and escalation (Slack/email are roadmap)
- Durable persistence and restart recovery (not yet implemented; the current backend is ETS)
- CLI interface, including the optional `loom tui` terminal operations view

No web UI, authentication flow, or separate UI service is required.

---

# 32. Follow-up Scope

The active sequence is local workflow acceptance, bounded replanning within Loom, then reliable local
execution and persistence. The implementation plan records acceptance criteria and current status.

Sandboxing, additional execution machines, further agent adapters, notifications and richer UI are
considered only when needed. There is no external-planner or execution-platform migration in the active
roadmap. Standalone Loom is a complete supported product, not a transitional deployment.

---

# 33. Engineering Principles

- OTP behaviours throughout the control plane.
- No shared mutable state between processes.
- Explicit ownership of every long-lived entity.
- Message passing for coordination.
- Workers are replaceable.
- Local execution is part of the standalone application.
- Git worktrees separate repository changes; they do not sandbox worker processes.
- Every execution is reproducible.
- Every state transition is explicit.
- Every failure is recoverable.
- Orchestration must be deterministic even if workers are not.
- Human involvement is bookended, not continuous.
- Every agent role — planning, coding, review, notification — sits behind an adapter; Loom core is agent-agnostic throughout.
- Capacity is a shared, finite, arbitrated resource across concurrent projects.
- Parallelism is bounded by the task graph and the capacity budget, never by headcount.

---

# 34. Definition of Success

Today: 8 engineers, 8 isolated Claude Code sessions, no coordination.

Given a request such as:

> "Implement JWT authentication with refresh tokens and integration tests."

agreed on collaboratively by the team and an LLM in one shared session, Loom should:

1. Capture the team + LLM's Objective Document (Human Touchpoint #1).
2. Decompose the objective into a task DAG via the Planner.
3. Create isolated Git worktrees for runnable tasks.
4. Launch multiple coding agents in parallel, across as many tasks as capacity allows.
5. Track execution through the Erlang control plane.
6. Validate and review each result automatically, looping back on failure up to the Retry Policy.
7. Merge accepted branches automatically (Trusted) or behind one approval action (Supervised), in dependency order.
8. Notify the requesting team once, with a complete execution history and summary, when the project reaches Completed — or immediately, if something required human judgment (Escalation, Human Touchpoint #2).

No engineer should need to run or babysit their own coding session for this objective.

The team should perceive Loom as a coordinated **AI engineering organization** they hand objectives to — not eight individual assistants they each have to drive themselves.
