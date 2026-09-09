# Loom — Standalone Erlang implementation plan

**Updated:** 2026-09-09
**Status:** Initial standalone workflow verified with four cloud coding bots. Add context and bounded replanning next.

## Progress checklist

**Standalone Loom is the product.** It includes its own planner, scheduler, workers, validation, review,
merge coordination and operator interface. The initial objective-to-merge workflow has passed live acceptance with Claude Code, Codex, Antigravity and Mistral Vibe. Continuous
replanning is still unfinished.

**DONE** means implemented and covered by the stated checks. **NOT DONE** means unfinished, including
work described in the PRD but not yet demonstrated. Component tests do not count as full live acceptance.

| Status | Area | Deliverable |
| --- | --- | --- |
| **DONE** | Architecture | Restore one standalone Erlang application with built-in planning and local execution |
| **DONE** | Planning | Parse Markdown objectives and invoke the configured planner adapter, Claude by default |
| **DONE** | Planning | Validate generated task graphs, enforce the task-count limit and create project/task processes |
| **DONE** | Execution | Launch local OS processes with arguments, environment, working directory, output capture and timeouts |
| **DONE** | Coding bots | Add OpenCode, Claude Code, Codex, Antigravity CLI and Mistral Vibe worker adapters with model selection and shared runtime contracts |
| **DONE** | Local models | Add optional Ollama structured planning/review adapters requiring explicit model selection |
| **DONE** | Scheduling | Resolve dependencies and admit workers through the shared capacity manager |
| **DONE** | Repository | Create Git branches/worktrees and collect changes and commits |
| **DONE** | Validation and review | Run configured validation commands, request reviews and handle bounded retries/escalation |
| **DONE** | Integration | Coordinate merges and require operator approval in supervised mode |
| **DONE** | Operations | Expose CLI/TUI project, task, execution, attention and operator-action views |
| **DONE** | Cleanup | Remove the external-plan HTTP API, migration contracts/fixtures and migration-only dependencies |
| **DONE** | Live acceptance | Run a real objective through planner, worker, validation, review, approval, merge and notification |
| **NOT DONE** | Planning | Supply relevant repository context to ground initial plans and follow-up decisions |
| **PARTIAL** | Agent communication | Worker MCP stdio tools, scope, records and operator resolution implemented; OpenCode discovery and live Claude flow pass; planner integration remains |
| **NOT DONE** | Replanning | Feed outcomes back to the built-in planner and safely apply bounded follow-up work |
| **NOT DONE** | Completion | Evaluate objective acceptance criteria against results and identify missing work before declaring success |
| **NOT DONE** | Reliability | Verify termination of worker descendants and capacity release on cancellation and timeout |
| **NOT DONE** | Reliability | Bound output accumulation and retained logs throughout execution |
| **NOT DONE** | Reliability | Persist workflow state and recover local executions without losing history or duplicating work |
| **NOT DONE** | Final acceptance | Demonstrate the standalone loop, including recovery and replanning, on a scratch repository |

**Latest verification (2026-09-10):** 136 EUnit tests passed, including scoped context, expiry/revocation,
idempotency, blocking/resumption, MCP protocol errors and configuration preservation. Escript/release
builds pass. Actual MCP stdio/RPC and OpenCode discovery passed in 3.72 seconds; the live Claude
producer/question/resumed-producer/dependent-consumer flow passed in 30.05 seconds. See the
[MCP acceptance record](../development/mcp-acceptance-2026-09-10.md).
Earlier verification covered the five coding-bot contracts, explicit worktree/branch prompts,
Antigravity worktree arguments, local Ollama adapters, runtime regressions and Unicode TUI rendering.
All five installed CLIs accepted the adapters' default arguments in help mode.
Packaged CLI help confirms `loom submit <objective.md>`. Fresh and default release builds and standalone startup
checks passed: the built-in planner is running, the runtime is local and no HTTP service is started.
Live Claude Code acceptance passed through planning, coding, validation, review, TUI, approval, merge
and notification. Codex and Mistral Vibe passed the same workflow. Antigravity passed in 94 seconds after
worktree/tool guidance fixes and two explicitly approved command rules. Both rules were removed after the
test and the original CLI settings restored exactly. See the [acceptance report](../development/live-acceptance-2026-09-09.md).
Local inference is opt-in; the acceptance runner never starts Ollama itself. A bounded OpenCode/Phi-4 Mini
probe passed. Retesting with a compact tool prompt and corrected Phi-4 template enabled native Bash
execution within the original 180-second deadline, but Phi-4 then generated malformed tool calls.
Coding acceptance still fails: no edits, commits or merge. The experimental
`scripts/run_phi4_acceptance.py` reproduces this with a private server, a 4 GiB cap and two CPU cores;
the final memory peak was 3.87 GiB. No global configuration changes remain.

**Next:** Supply repository context, add planning-side MCP/tool use, and implement bounded replanning
and objective-level acceptance within Loom (Phase 3). The first worker communication slice is complete.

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

## Phase 2 — Demonstrate the original standalone workflow (complete)

- [x] Prepare a repeatable scratch copy of `test/fixtures/toy_repo` and its Markdown objective.
- [x] Configure the built-in Claude planner/reviewer, selectable cloud-backed worker and validation commands in the scratch acceptance runner.
- [x] Submit the objective through the packaged CLI and observe its tasks through CLI/TUI.
- [x] Verify local execution, captured output, validation/review results and the supervised merge gate.
- [x] Approve the concrete change and verify the target commit and completion notification.
- [x] Record commands, model/adapter configuration, outcomes and any failures.

Acceptance: one real objective becomes a reviewed, validated and approved change in the scratch
repository through Loom's own planner and local workers. A fake adapter test or the provider connectivity
probe does not satisfy this phase. Fix failures in this workflow before broadening the architecture.

## Phase 3 — Close the loop with the built-in planner (not done)

The restored planner performs one initial decomposition. Task-level validation/review retries already
exist; they do not amount to project-level replanning. Loom does not currently gather repository context
for planning, and the default Claude planner invocation disables tools. Graph validation checks structure;
it does not establish that the proposed work is technically sound or covers the objective.

Implementation reference: [MCP servers and agent communication](mcp-servers.md) documents stdio tools,
scope, question/blocker lifecycle and staged acceptance. The worker slice has live evidence; the
planning and replanning work below remains incomplete. The [integration guide](../development/agent-integrations.md)
describes the already implemented workers, local model adapters and runtime fixes.

- [ ] Supply bounded repository context: baseline revision, relevant code/interfaces, tests and project instructions.
- [x] Implement Loom's local MCP interface for reading task/shared context, publishing findings, asking questions and reporting blockers; define tool descriptions, argument schemas and structured results.
- [x] Configure opt-in MCP discovery, permitted tools and instructions for OpenCode and Claude workers without global settings changes.
- [x] Bind worker requests to the authorized project/task/execution, record source revisions and route questions/blockers to the operator; return retrievable pending request identifiers.
- [x] Demonstrate actual stdio calls and OpenCode discovery, plus a live Claude finding reaching a dependent worker after a blocking question is resolved through the CLI.
- [x] Hold successful worker results before validation while blocking requests remain; release capacity and preserve history across a bounded new execution after resolution.
- [ ] Add planning scopes and configure discovery/tool use for planning sessions; route appropriate requests to the planner.
- [ ] Demonstrate a live OpenCode model calling Loom tools and publishing/consuming shared findings (discovery already passes).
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

- [ ] Confirm cancellation/timeout terminates worker descendants and releases resources once. The live acceptance run confirmed that closing a port can leave OpenCode alive; the test runner performs its own cleanup, while the runtime fix remains outstanding.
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
