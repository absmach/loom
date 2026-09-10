# Implementation plan

Updated 2026-09-10. Standalone Loom remains the product: a built-in planner and local
workflow, without a required external control service. Repository-aware planning and
live OpenCode MCP calls are verified. The next work is Phase 3's bounded feedback loop.
Worker-to-planner clarification is implemented and its deterministic regression tests
pass; live clarification remains unverified. Requirements are in the [PRD](product-requirements.md).
Initial objective clarification and operator-driven resumption are now implemented;
bounded automatic repair and follow-up replanning are now implemented. The next
implementation work is independent objective-level acceptance.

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
| Bounded automatic repair and follow-up graph updates | Implemented; deterministic validation, live repair unverified |
| Independent objective-level acceptance | Remaining |
| General descendant termination and bounded output accumulation | Remaining |
| Durable state and restart reconciliation | Remaining |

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

Remaining work:

1. Evaluate objective acceptance criteria against repository and validation evidence;
   add bounded follow-up work or escalate when evidence is missing.
2. Extend revision-applicability rules for shared findings beyond source tags and
   planner instructions to verify their relevance.

Live automatic repair, worker clarification, and initial-intake clarification acceptance remain unverified. Deterministic
fixtures cover their state transitions; they do not establish live model judgment quality.

Acceptance requires both a recoverable failure followed by planned repair and a case
where completed tasks leave an objective criterion unmet. The latter must produce
follow-up work or escalation without declaring success or bypassing approval.
Repeated failures must stop at a visible bound.

[MCP design](mcp.md) defines the implemented planning and worker boundaries.
Revision-applicability rules for shared findings require additional design and tests.

## Phase 4: reliability and recovery

- Terminate worker descendants on cancellation and timeout; release resources once.
- Bound streaming buffers and retained output while preserving useful execution history.
- Define durable local state, identifiers, log references, and workflow ownership.
- Reconstruct coordinators and reconcile live or uncertain executions before retrying.
- Exercise crashes, exhausted budgets, pending/failed approvals, and interrupted merges.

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
