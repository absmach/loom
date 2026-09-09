# Loom — Standalone Erlang implementation plan

**Updated:** 2026-09-09
**Status:** Built-in planning and local process execution restored. Complete and verify the standalone workflow next.

## Progress checklist

**Standalone Loom is the product.** It includes its own planner, scheduler, workers, validation, review,
merge coordination and operator interface. The live objective-to-merge acceptance run and continuous
replanning are still unfinished.

**DONE** means implemented and covered by the stated checks. **NOT DONE** means unfinished, including
work described in the PRD but not yet demonstrated. Component tests do not count as full live acceptance.

| Status | Area | Deliverable |
| --- | --- | --- |
| **DONE** | Architecture | Restore one standalone Erlang application with built-in planning and local execution |
| **DONE** | Planning | Parse Markdown objectives and invoke the configured planner adapter, Claude by default |
| **DONE** | Planning | Validate generated task graphs, enforce the task-count limit and create project/task processes |
| **DONE** | Execution | Launch local OS processes with arguments, environment, working directory, output capture and timeouts |
| **DONE** | Scheduling | Resolve dependencies and admit workers through the shared capacity manager |
| **DONE** | Repository | Create Git branches/worktrees and collect changes and commits |
| **DONE** | Validation and review | Run configured validation commands, request reviews and handle bounded retries/escalation |
| **DONE** | Integration | Coordinate merges and require operator approval in supervised mode |
| **DONE** | Operations | Expose CLI/TUI project, task, execution, attention and operator-action views |
| **DONE** | Cleanup | Remove the external-plan HTTP API, migration contracts/fixtures and migration-only dependencies |
| **NOT DONE** | Live acceptance | Run a real objective through planner, worker, validation, review, approval, merge and notification |
| **NOT DONE** | Planning | Supply relevant repository context to ground initial plans and follow-up decisions |
| **NOT DONE** | Agent communication | Expose Loom context, findings, questions and blockers through MCP and configure agent tool discovery |
| **NOT DONE** | Replanning | Feed outcomes back to the built-in planner and safely apply bounded follow-up work |
| **NOT DONE** | Completion | Evaluate objective acceptance criteria against results and identify missing work before declaring success |
| **NOT DONE** | Reliability | Verify termination of worker descendants and capacity release on cancellation and timeout |
| **NOT DONE** | Reliability | Bound output accumulation and retained logs throughout execution |
| **NOT DONE** | Reliability | Persist workflow state and recover local executions without losing history or duplicating work |
| **NOT DONE** | Final acceptance | Demonstrate the standalone loop, including recovery and replanning, on a scratch repository |

**Latest verification (2026-09-09):** 101 EUnit tests passed after restoring the original planning path.
Packaged CLI help confirms `loom submit <objective.md>`. Fresh and default release builds and standalone startup
checks passed: the built-in planner is running, the runtime is local and no HTTP service is started.
No live model-driven objective run is claimed.

**Next:** Configure and run the original local workflow against the toy repository, record the result,
and resolve concrete gaps before adding the built-in replanning loop.

Keep this table, the detailed checklist and verification evidence current after each implementation
change. Mark work complete only after the relevant acceptance checks pass. Record blockers explicitly.

## Scope and restored architecture

The [PRD](prd.md) describes the standalone product. The earlier external-planner/distributed-execution
migration has been withdrawn; [ADR 0003](../decisions/0003-standalone-erlang-first.md) records the correction.

```text
Markdown objective
    -> loom_api
    -> built-in loom_planner
    -> configured planner adapter
    -> graph validation and project/task creation
    -> scheduler and local workers
    -> validation, review, supervised approval and merge
    -> completion notification or escalation
```

The planner is an Erlang/OTP process in Loom. It invokes an agent/model through the existing adapter
behaviour and validates the resulting graph. Model output remains structured JSON internally; users
submit Markdown objectives through the original CLI/API. Graph validation is retained in `loom_graph`
and called by `loom_planner:validate_graph/1`.

The execution backend is `loom_runtime_local`, using Erlang's `open_port`. Git worktrees separate changes;
processes run on the host without sandboxing. Existing behaviours and adapter options remain ordinary
implementation boundaries. There is no external planner mode or external execution service to deploy.

The checked-in configuration keeps scheduling, validation, review and merge disabled until the operator
supplies repository paths and enables the stages. Follow [Running Loom](../operators/running-loom.md).

## Phase 1 — Restore the original local implementation (complete)

- [x] Restore `loom_objective`, `loom_planner` and the planner adapter behaviour/Claude implementation.
- [x] Restore planner supervision and the original `loom_api:submit(Markdown)` and CLI submission path.
- [x] Keep the extracted DAG validation helper and the test synchronization fix.
- [x] Remove the JSON admission service and loopback HTTP listener.
- [x] Remove the expanded external contracts, revision-preview module and migration-only fixtures/clients.
- [x] Remove the HTTP dependency and restore original configuration and operator instructions.
- [x] Replace the migration roadmap with this standalone progress checklist.
- [x] Pass restored parser, planner, graph, CLI, runtime and application wiring tests.

## Phase 2 — Demonstrate the original standalone workflow (not done)

- [ ] Prepare a scratch copy of `test/fixtures/toy_repo` and its Markdown objective.
- [ ] Configure the built-in planner, local OpenCode worker, validation commands and review adapter.
- [ ] Submit the objective through the packaged CLI and observe its tasks through CLI/TUI.
- [ ] Verify local execution, captured output, validation/review results and the supervised merge gate.
- [ ] Approve the concrete change and verify the target commit and completion notification.
- [ ] Record commands, model/adapter configuration, outcomes and any failures.

Acceptance: one real objective becomes a reviewed, validated and approved change in the scratch
repository through Loom's own planner and local workers. A fake adapter test or the provider connectivity
probe does not satisfy this phase. Fix failures in this workflow before broadening the architecture.

## Phase 3 — Close the loop with the built-in planner (not done)

The restored planner performs one initial decomposition. Task-level validation/review retries already
exist; they do not amount to project-level replanning. Loom does not currently gather repository context
for planning, and the default Claude planner invocation disables tools. Graph validation checks structure;
it does not establish that the proposed work is technically sound or covers the objective.

- [ ] Supply bounded repository context: baseline revision, relevant code/interfaces, tests and project instructions.
- [ ] Implement Loom's local MCP interface for reading context, publishing findings, asking questions and reporting blockers; define tool descriptions, argument schemas and structured results.
- [ ] Configure MCP discovery and permitted tools when launching OpenCode and planning sessions, and include instructions explaining when to use them.
- [ ] Bind MCP requests to the authorized project/task/execution, record findings with source revisions, and route questions/blockers through Loom; return pending request identifiers when an answer requires later action.
- [ ] Demonstrate an OpenCode worker discovering and calling Loom tools, a published finding reaching a dependent worker/planner, and a question or blocker receiving a retrievable resolution.
- [ ] Give the built-in planner structured task outcomes and relevant review/validation feedback.
- [ ] Define bounded repair/continuation decisions and explicit human escalation conditions.
- [ ] Evaluate the objective's acceptance criteria against accumulated validation/review evidence and repository state; identify missing work or escalate when completion cannot be established.
- [ ] Preserve started executions and completed history when adding or changing pending work.
- [ ] Revalidate dependencies and enforce capacity, budget and approval rules for follow-up work.
- [ ] Demonstrate a failed validation/review followed by planned repair, successful retest and completion.
- [ ] Demonstrate completed tasks with an unmet objective criterion producing follow-up work or escalation, without declaring success or bypassing approval.

Acceptance: Loom's own planner can respond to a recoverable failure and finish the objective without a
separate planning service. Completion is supported by evidence for the objective's acceptance criteria.
Repeated failures reach a bounded, visible escalation rather than an infinite loop.

## Phase 4 — Make the standalone workflow reliable (not done)

- [ ] Confirm cancellation/timeout terminates worker descendants and releases resources once.
- [ ] Bound streaming buffers and stored output; retain useful log references and execution history.
- [ ] Define durable local workflow ownership, identifiers and persistence.
- [ ] Reconstruct coordination after restart and reconcile existing local processes before retrying work.
- [ ] Exercise crashes, uncertain execution outcomes, exhausted budgets and failed approvals.

Acceptance: a restarted Loom preserves task and execution history and does not silently duplicate work.
Cancellation, resource accounting and escalation remain correct under the tested failure cases.
Implementation choices follow this local workflow; an external platform is not a prerequisite.

## Later, only when required

Sandboxing and additional execution machines are outside the current implementation phases. Revisit them
when a concrete isolation or capacity requirement appears. Standalone Loom must remain useful and complete
without either. There is no scheduled migration to another planner or execution platform.

## Verification

```sh
rebar3 eunit
rebar3 escriptize
rebar3 release
```

Use [Testing](../development/testing.md) for component and packaged-client checks, and
[Running Loom](../operators/running-loom.md) for actual workflow configuration. Keep tests hermetic except
for the explicitly configured live acceptance run. A release build verifies packaging, not agent behavior.
