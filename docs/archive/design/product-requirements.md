# Coding product requirements

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

This document specifies the standalone coding workflow that remains supported
during extraction of the shared engine. The overall product boundary is now
defined by [Loom product architecture](loom-product.md) and
[ADR 0004](../../internal/decisions/0004-embedded-engine-and-public-interfaces.md).

Loom coordinates existing coding agents so an operator can submit a bounded
engineering objective and receive reviewed, integrated changes or an actionable
escalation. The product owns workflow, repository coordination, and evidence; the
selected agents own code generation and model access.

This document describes the coding product. The [implementation plan](implementation-plan.md)
tracks delivery, and [user documentation](../../README.md) describes current behavior.

## Platform requirement inherited by the coding product

The [Loom platform PRD](loom-platform-prd.md) is the canonical statement of the
owner-approved agent-first goal (2026-10-05). **Agents are the primary workflow authors
and operators; maximizing their ability to create, validate, test, deploy, inspect
and revise workflows is a central product requirement.** Coding workflows must expose
the same small public authoring path and evidence-based operations as non-coding
consumers. Humans retain objectives, product policy and required approval decisions.

The [complete programme](loom-completion-plan.md), W19, and the
[agent authoring plan](agent-authoring-plan.md) sequence this work and its measured
acceptance gates. The standalone descriptions below retain their original product
scope and historical behavior; use the programme and current guides for shipped
platform capabilities. A coding demonstration alone does not qualify platform
agent authoring, deployment, multi-application reuse or recovery.

## Product boundary

The current coding product is a standalone Erlang/OTP application with a built-in planner, local execution,
shared capacity, validation, review, merge coordination, notifications, and CLI/TUI
operations. It must remain useful without an external planning or execution service.
[ADR 0003](../decisions/0003-standalone-erlang-first.md) records its original scope;
ADR 0004 preserves this behavior as an optional consumer of the shared engine.

Objectives are drafted collaboratively outside Loom and submitted as Markdown.
Loom is not a product-discovery assistant, model host, prompt library, general
project-management system, or replacement for Git and CI. It does not choose
business requirements on behalf of the requester.

## Operator workflow

1. Submit an objective with constraints, non-goals, observable acceptance criteria,
   requester, and autonomy level; optionally suggest a decomposition.
2. Inspect progress and answer clarifications or escalations when needed.
3. Approve integration for supervised objectives.
4. Receive a completion or failure notification with supporting evidence.

Human intervention should be bounded and purposeful. The system must surface missing
information, exhausted retries, resource limits, and unsafe or ambiguous continuation
rather than inventing answers or retrying forever.

`supervised` is the default autonomy level: validated and accepted changes wait for
operator merge approval. `trusted` allows eligible merges automatically. Neither
mode bypasses validation, review, dependencies, capacity, or escalation policy.

## Planning and completion

The built-in planner converts an objective into a validated task dependency graph.
Task packages must be bounded and include sufficient context for the assigned worker.
Plans should be grounded in the repository baseline, relevant code and tests,
project instructions, and the objective's constraints.

The complete product must feed structured execution, validation, review, and shared
context outcomes back into planning. Repairs and follow-up work must have explicit
limits and human escalation conditions. Replanning must preserve started executions
and completed history, validate the resulting graph, and respect existing budgets,
capacity limits, and approval requirements.

Objective acceptance must be evaluated against accumulated evidence and repository
state. Completing every currently planned task is insufficient when an objective
criterion remains unmet. Missing work must produce bounded follow-up tasks or a
visible escalation before objective success is declared.

Initial decomposition, bounded committed repository context, optional Claude planning
MCP inspection, structural graph validation, and bounded automatic repair with
follow-up graph updates exist today. Optional independent objective acceptance
checks the integrated target, produces bounded follow-ups or escalation, and gates
completion. Arbitrary graph replacement remains outside the supported mutation shape.

## Tasks and repository ownership

A project owns one objective and a directed acyclic task graph. Tasks carry stable
identity, description, acceptance criteria, dependencies, priority, expected files,
worker selection, timeout, retry policy, and repository metadata.

Each task has its own branch and Git worktree. The repository manager owns workspace
creation and repository topology. Workers edit and commit on the assigned task branch;
the merge coordinator owns integration into the target branch. Downstream tasks must
wait for required integrations when merge coordination is enabled.

Validation and review inspect the task result in its worktree. Integration must
refuse a dirty target checkout and handle conflicts explicitly. Worktrees isolate
Git changes but do not create an operating-system security sandbox.

## Execution and capacity

A task may have multiple executions. Each attempt has a separate identity, lifecycle,
runtime location, timing, output, exit status, and available commit/change metadata.
Retries must preserve earlier execution records and stop at the configured limit.

Workers use replaceable adapters; selecting a provider model behind an integrated
agent must not require a new Loom adapter. Runtime execution accepts explicit
arguments, working directory, environment, timeouts, and output callbacks. Local
host processes are the initial backend; additional isolation and remote execution
can follow concrete requirements.

Several projects share a global capacity manager. Admission must respect worker
limits, priority within projects, fairness across projects, and available budget
information. Track token usage and cost when providers report them, and make gaps
visible. Current reported-cost accounting is not a hard provider billing limit.

Timeout, cancellation, crash, and normal completion must release capacity exactly
once. The complete reliability implementation must also terminate external process
descendants and bound both streaming and retained output.

## Validation, review, and integration

Configured validation commands provide reproducible local evidence. A reviewer
returns an explicit acceptance, revision, or rejection result with feedback and
findings. Invalid review output or execution failure must enter bounded repair or
escalation handling.

A successful agent process or persuasive final message does not establish task
success. Validation, review, commit evidence, and the applicable merge gate must all
be satisfied. External CI callbacks may be integrated later; local validation is
the currently implemented path.

Supervised approval must refer to an eligible change and record the operator and
result. Approval failures and merge conflicts must remain visible. Trusted mode
changes the approval requirement, not the other gates.

## Shared context and MCP

Workers need a structured way to share findings, retrieve relevant context, ask
questions, and report blockers. MCP exposes these operations through execution-scoped
tools. Records must retain origin, source revision where applicable, status, and
operator resolutions, with bounded inputs and idempotent mutations.

Unresolved blocking requests must prevent validation and merge. Once resolved,
continuation must preserve history and obey retry policy. The current implementation
starts a new execution after a completed worker waits for context.

Planner-side read-only tools have their own authorized scope and bounded repository
access. Worker-to-planner questions and initial planning clarification/resumption
are implemented. Shared findings carry conservative revision-applicability checks:
source commit ancestry and an identical committed repository tree establish revision
compatibility; changed or missing evidence remains stale or unknown. This does not
prove the semantic truth of a finding. Implemented
planning and worker contracts are in [MCP design](mcp.md).

## Operations and notifications

The CLI and terminal UI consume public API snapshots and actions. The TUI prioritizes
attention items, project/task progress, worker placement, elapsed time, capacity,
recent events, and bounded execution output. Operator actions include merge approval,
cancellation, and escalation retry or abandonment, with confirmation and audit data.

`loom_tui` remains a separate umbrella application hosted by `loom_cli`, following
[ADR 0001](../decisions/0001-terminal-ui-application.md). The interface is a single-user
operations view, not a settings editor, graph editor, or multi-user web service.

Completion and escalation notifications identify the project, recipient, outcome,
and evidence. Delivery failures must be recorded without corrupting workflow state.
The current log adapter provides local delivery; email or chat adapters are optional
future integrations.

## State, audit, and recovery

Persistence must cover objectives, tasks, dependencies, executions, gate results,
merges, shared context, notifications, resource accounting, and event history. Domain
changes append audit events through the owning component. Large logs may use separate
storage with stable references.

The complete product must reconstruct coordinators after restart, reconcile existing
local processes and uncertain outcomes before retrying, preserve pending approvals,
and avoid duplicate execution or resource release. It must expose cases that cannot
be reconciled safely rather than silently assuming success.

The current ETS backend is ephemeral and does not provide this recovery. A durable
backend and restart ownership rules are required before claiming restart safety.

## Trust and acceptance boundary

The current deployment trusts the local user and Erlang distribution credential.
Requester and operator labels are audit metadata, not authenticated accounts. Worker
MCP capabilities narrow that interface but do not isolate a malicious process running
as the same user. Multi-user authorization and network service exposure require a
separate design.

A complete standalone acceptance run must demonstrate objective intake, grounded
planning, coding, verification, review, required approval, integration, and notification.
It must also demonstrate bounded repair, detection of an unmet objective criterion,
and recovery without lost history or duplicated work. Component tests and isolated
model probes support this evidence but cannot replace it.
