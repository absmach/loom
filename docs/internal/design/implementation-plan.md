# Implementation plan

Updated 2026-09-10. Standalone Loom remains the product: a built-in planner and local
workflow, without a required external control service. Repository-aware planning and
live OpenCode MCP calls are verified. The next work is Phase 3's bounded feedback loop.
Worker-to-planner clarification is implemented and its deterministic regression tests
pass; live clarification remains unverified. Requirements are in the [PRD](product-requirements.md).
Initial objective clarification and operator-driven resumption are now implemented;
the next implementation work is bounded repair and continuation decisions.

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
| Bounded project replanning and objective-level acceptance | Remaining |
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

The current planner performs initial decomposition. Existing task retries and worker
MCP communication are useful foundations, but do not implement project-level replanning.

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

Remaining work, in dependency order:

1. Feed structured execution, validation, review, and shared-context outcomes into
   bounded repair or continuation decisions with explicit escalation limits.
2. Apply graph changes without rewriting started executions or completed history.
   Revalidate dependencies and preserve capacity, budget, and approval policy.
3. Evaluate objective acceptance criteria against repository and validation evidence;
   add bounded follow-up work or escalate when evidence is missing.

Live worker and initial-intake clarification acceptance remain unverified. Deterministic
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
