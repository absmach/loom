# Core concepts

Loom is a control plane around coding agents. The main unit visible to a user is a project; the unit of
work is a task; the concrete attempt to run an agent is an execution.

## Objective document

An objective document captures the requested outcome, constraints, non-goals, acceptance criteria,
requester, and autonomy level. Loom parses the Markdown into structured data before invoking a planner.
Malformed documents are rejected before a project starts.

The planner converts the objective into a directed acyclic graph (DAG). Loom rejects empty graphs,
duplicate task IDs, unknown or self-dependencies, cycles, and malformed task fields.

With a repository configured, planning uses a committed revision, file index, and
project instructions. The Claude planner can inspect code and tests through optional
[read-only MCP tools](mcp.md#enable-repository-aware-planning). Loom records the inspected
revision and tool-call evidence. If essential information is missing, planning pauses
as an intake until the operator answers; see [CLI intake commands](cli.md#clarify-an-objective-before-execution).

## Project

A project owns one objective and its task graph. Project IDs are generated as `project-N`. A project is
`active`, `evaluating`, `escalated_for_human_review`, `completed`, or `failed`.
Completion checks all tasks in the current graph, including follow-ups;
merge-enabled projects require their integration. With
[objective acceptance](configuration.md#objective-acceptance) enabled, the integrated
result must also satisfy every original criterion. An assessment can create bounded
follow-up work or escalate missing evidence. A graph with every task completed can
therefore still have an unfinished objective.

## Task

A task contains a title, description, acceptance criteria, dependencies, priority, expected files,
worker type, timeout, retry policy, and Git workspace metadata. Planner task IDs are qualified with the
project ID, for example `project-1/add-health-endpoint`.

The task lifecycle is:

```text
created
  -> waiting_dependencies
  -> ready
  -> running
  -> validating
  -> reviewing
  -> completed
```

A worker that finishes with unresolved blocking questions enters `waiting_for_context`
before validation. Answering those requests schedules a new execution under retry policy.
See [MCP questions and blockers](mcp.md#answer-questions-and-blockers).

Failure paths can return a task to `ready`, escalate it for human review, or terminate it as `failed` or
`cancelled`. A review may request revision, consuming the same retry policy. Once retry attempts reach
the configured maximum, the task becomes `escalated_for_human_review`.

With [automatic repair](configuration.md#automatic-repair-and-replanning) enabled,
execution, validation, and review failures enter `waiting_for_repair`. A bounded
planner call supplies repair instructions for the same task and can add follow-up
tasks before its unstarted consumers. The task retains its original criteria,
worktree, and histories. New work follows the normal scheduling and approval gates;
running and completed consumers cannot be rewritten. Invalid plans, uncertainty,
timeouts, budget denial, and exhausted repair limits escalate to the operator.
Cancellation prevents a late repair response from resuming the task.

Dependencies normally unblock after completion. When merging is enabled, downstream tasks wait until
their dependencies are integrated into the target branch.

## Execution

An execution is one attempt to run one task. Its status is `queued`, `running`, `completed`, `failed`,
`denied`, or `cancelled`.

Execution records include, when available:

- adapter, model, runtime, node, and OS process ID;
- queue, start, heartbeat, finish, and duration timestamps;
- branch, worktree, base commit, resulting commit, and changed files;
- bounded output, exit status, timeout and cancellation details;
- token usage and cost reported by the adapter.

The task inspector shows the latest execution and a bounded tail of its output.

## Capacity

The global capacity manager limits concurrent workers. Requests are priority-ordered within a project
and dispatched round-robin across projects. It also tracks reported costs and can deny work when a
global or project budget is exhausted. Automatic repair planning and objective
assessment share these slots and reported-cost budgets; queued requests recheck
budgets before launch.

Worker capacity denial and queuing are operational states, not task failures. The TUI explains these
states and shows active worker placement. A denied repair-planning request escalates
the task; a denied objective assessment escalates the project.

## Repository and worktree

When `repo_path` is configured, the repository manager creates a task branch and Git worktree from the
configured base reference. Workers run inside that worktree. Validation and review inspect the same
isolated result, and the merge coordinator integrates accepted branches into the target branch.

Loom refuses to merge into a dirty target checkout and aborts failed rebases or merges.
Worktrees separate Git changes; they do not sandbox the agent from the host operating system.

## Validation, review, and merge

These are independent gates and are opt-in:

- Validation runs configured local commands and records each result.
- Review asks a review adapter for `accept`, `revision_required`, or `reject`.
- Merge rebases and merges the task branch, then marks the dependency as integrated.

With `supervised` autonomy, every merge candidate waits for operator approval. With `trusted` autonomy,
eligible candidates merge automatically. Escalations still require an operator.

## Events and attention

Loom records task transitions, capacity decisions, validation and review results, merge approvals,
cancellations, and notifications. The TUI presents recent activity and tasks needing attention.

Attention currently includes:

- objective acceptance escalations and interrupted assessments requiring reconciliation;
- tasks escalated after retries are exhausted or a repair needs operator review;
- failed tasks;
- supervised merge candidates awaiting approval;
- tasks waiting for answers to blocking questions or blockers.

Operator actions are recorded with the supplied identity and, for cancellation, a reason.

## Identity and trust

Loom is currently a local, single-user system. `Requested By` labels a project and `LOOM_APPROVED_BY`
labels operator actions, but neither is an authenticated account. Distributed Erlang's cookie protects
node connectivity; anyone with access to that cookie and network surface should be treated as trusted.
