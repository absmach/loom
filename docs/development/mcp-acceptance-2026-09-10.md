# First Phase 3 MCP acceptance — 2026-09-10

The first worker communication slice passed through the packaged `loom mcp` stdio bridge and the
running Loom node. This is communication acceptance, separate from the earlier coding/merge fixture.

| Check | Result |
| --- | --- |
| EUnit | **PASS**, 136 tests, zero failures |
| Escript/release packaging | **PASS** |
| Xref | 95 unused-export warnings (including OTP callbacks); no other warnings or undefined calls |
| Two actual MCP stdio clients, operator CLI resolution and real OpenCode discovery | **PASS**, 3.72 seconds |
| Live Claude producer, blocking question, new producer execution and dependent consumer | **PASS**, 30.05 seconds |
| General local Phi-4 coding | Unchanged: fails the earlier coding fixture |
| Planning-side MCP and bounded replanning | Not implemented in this slice |

## Implementation exercised

- `loom_context` is supervised by `loom_sup` and stores context items/events through `loom_store`.
- Four tools expose assigned/shared context, findings, questions and blockers.
- Random execution capabilities expire, are revoked after adapter completion and disappear on owner
  death/service restart. Calls verify current task, execution and project state.
- Mutations validate input and deduplicate identical retries; a conflicting retry fails.
- OpenCode and Claude launchers inject scoped connection configuration without modifying global files.
- `loom requests` and `loom answer` expose operator resolution through the existing API/RPC path.
- A successful worker result with a pending blocking request enters `waiting_for_context` before
  validation. Capacity is released; resolution schedules a new execution under retry policy.
- Read audit events record the execution and returned context item IDs; no scope token is recorded.

## Wire and discovery test

```sh
python3 scripts/run_mcp_acceptance.py
```

The fixture starts its own Loom node and creates two running execution scopes. Two real escript
processes exchange MCP initialization/discovery/tool messages over stdin/stdout. The producer records
a finding and question, the operator CLI resolves the question, and the consumer retrieves both.
A supplied cross-project selector is rejected. Real `opencode mcp list` then reports `loom connected`.
No model generation or download is involved in this test.

Final evidence: `/tmp/loom-mcp-eax41hry/result.json`, `wire-result.json`, `opencode-discovery.log`,
bridge logs and `snapshot.json`. An earlier pass is retained at `/tmp/loom-mcp-5wxtqh18/`.

## Live communication test

```sh
python3 scripts/run_mcp_acceptance.py --live --timeout 300
```

The fixture creates a scratch repository and a two-task dependency graph. The workers are real Claude
CLI sessions with the four MCP tools and native tools disabled. The configured default cloud model
reported Claude Sonnet 4.6 in the worker output. No local model or Antigravity session is started.

1. The producer reads its scoped context, publishes the exact interface finding and asks the fixed
   blocking fixture question through MCP.
2. The worker finishes its turn. Loom enters `waiting_for_context` instead of validation, releases
   capacity, and retains the first execution history.
3. The test verifies the exact question and blocked state before answering through `loom answer`.
   This automatic answer applies only to the disposable fixture's expected question.
4. A second producer execution retrieves the resolved answer and completes the communication task.
5. The dependent consumer starts, reads shared context, and publishes the expected acknowledgement.
   The `context_read` audit event records returned item IDs for that consumer execution.

There are exactly two completed producer executions and one completed consumer execution. The review
adapter is a deterministic checker of communication records; it is not independent cloud code review.
Validation has no coding commands, and merge is disabled because this fixture requires no file change.
No objective planning adapter is invoked: the small graph is supplied by the fixture. These choices
isolate the new communication path without implying that the rest of Phase 3 is implemented.

Final evidence: `/tmp/loom-mcp-xjwiualx/result.json`, `blocked.json`, `snapshot.json`, `producer.log`,
`consumer.log` and `loom.log`. An earlier live pass is retained at `/tmp/loom-mcp-2huyxb3t/`.

## Limits and cleanup

The bridge implements MCP 2025-11-25 stdio, not HTTP or the newer discovery lifecycle. The local trust
model remains distributed Erlang node authentication plus a scoped MCP API; it does not isolate a
malicious same-user process with access to the node cookie. Findings retain claimed source revisions;
automatic Git verification and staleness evaluation are not implemented by the context service.

Wire-test scope files are removed, and fixture nodes/bridges/workers are stopped after testing. The
runner changes no global agent configuration or permissions. ETS state remains ephemeral and general
runtime descendant termination remains separate Phase 4 work. `/tmp` evidence is local and may be
removed by system cleanup. See the [MCP guide](../design/mcp-servers.md) for operational configuration
and the [implementation plan](../design/implementation-plan.md) for remaining work.

Final cleanup inspection found no fixture processes and no remaining scope files. Antigravity settings
still matched the original pre-test backup. Python syntax, 89 local documentation links, JSON examples
and `git diff --check` also passed.
