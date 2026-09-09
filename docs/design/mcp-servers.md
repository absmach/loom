# MCP servers and agent communication

**Status on 2026-09-10: the first local MCP communication slice is implemented.**

Loom now exposes four execution-scoped tools through `loom mcp`, a stdio bridge to the existing
Erlang node. OpenCode discovery and a live Claude producer/consumer workflow have passed. Repository
investigation for planning, planner-side tool sessions and project-level replanning remain unfinished.
This is the first milestone within [Phase 3](implementation-plan.md#phase-3--close-the-loop-with-the-built-in-planner-not-done),
not completion of that phase.

## Implemented architecture

```mermaid
flowchart LR
    Host[OpenCode or Claude coding CLI] -->|MCP stdio| Bridge[loom mcp bridge]
    Bridge -->|Existing Erlang RPC| API[loom_api]
    API --> Context[Supervised loom_context service]
    Context --> Store[loom_store context_items and events]
    Operator[loom requests / loom answer] --> API
    Task[Task state machine] -->|Check pending blocking requests| Store
    API -->|Resolution notification| Task
```

`loom_context` is a new child of the top-level supervisor. It serializes scoped tool calls, mutations
and resolutions. Records use the store facade; the current ETS backend still loses them on VM restart.
A bridge holds protocol lifecycle state, while project state remains in Loom. There is no separate
model, HTTP listener, service deployment, or external MCP dependency.

A coding CLI is the MCP **host**, its client discovers and invokes tools, and `loom mcp` serves the
protocol. Ollama remains a model inference endpoint, not this communication service. Existing CLI/TUI
RPC also remains separate from MCP. See the official
[MCP architecture](https://modelcontextprotocol.io/docs/2026-07-28/learn/architecture).

### Protocol and transport

The bridge implements **MCP 2025-11-25 over stdio**, the revision exercised by the installed clients.
It supports `initialize`, `notifications/initialized`, `ping`, `tools/list` and `tools/call`. It advertises
only tools; resources, prompts, subscriptions, sampling and HTTP transport are not implemented.
It returns both text and structured tool results. Protocol/envelope errors use JSON-RPC errors;
domain failures return tool results with `isError: true`.

Requests are newline-delimited UTF-8 JSON with a 65,536-byte line limit. Oversized input receives an
error and closes the bridge. Standard output contains protocol messages; diagnostics go to stderr.
The bridge exits on stdin EOF. Individual RPC calls have a 10-second timeout; mutations use idempotency
keys so a client can retry an uncertain result. Context calls are synchronous and short-lived; this is
not an implementation of long-running MCP tasks or interactive request cancellation.

This bridge does not reuse `loom_runtime_local` for its input stream. That runtime continues to give
one-shot coding processes EOF on stdin and combine their diagnostic output. The coding client owns the
bridge subprocess and its bidirectional connection. Protocol reference:
[MCP 2025-11-25 lifecycle](https://modelcontextprotocol.io/specification/2025-11-25/basic/lifecycle).
Newer protocol revisions require separate compatibility work; a pass for this revision is not a claim
of support for 2026-07-28 discovery or HTTP semantics.

## Enable a worker connection

Build the escript and release, and configure the worker's project options:

```erlang
worker_adapter => loom_adapter_claude,
worker_options => #{
  timeout_ms => 300000,
  mcp => #{command => "/absolute/path/to/loom/_build/default/bin/loom"}
}
```

`loom_adapter_opencode` accepts the same `mcp` option. MCP is disabled by default. The command must be
an absolute path to the built escript. The worker requires a scheduler-issued execution ID and a
positive timeout no greater than one hour. Explicit `args` overrides are rejected in MCP mode because
they can discard the task prompt. Other worker adapters currently reject MCP configuration; their
ordinary coding modes continue to work.

The launcher injects the server definition and a short prompt explaining shared context and blocking
requests. OpenCode receives a `loom` local server in `OPENCODE_CONFIG_CONTENT`; existing content fields
and other server entries are preserved. A conflicting `loom` entry in that content is rejected.
Other configuration files retain OpenCode's normal precedence and are not rewritten. Claude receives
`--mcp-config` and permission entries for the four Loom tools. Existing provider restrictions can still
prevent access; tool startup alone is not proof of a successful call. Registration format reference:
[OpenCode local MCP servers](https://opencode.ai/docs/mcp-servers/#local).

There are no global settings edits or generated credential files. Credentials and the actual node/cookie
are supplied in the process environment. `ERL_FLAGS` is preserved when present; otherwise the bridge
uses two schedulers. Scope expires with the configured timeout, is revoked when the adapter finishes,
and is removed if its owning worker process dies. A context-service restart invalidates all scopes.

## Implemented tools and contracts

Names below are actual server tool names. Hosts may display their own prefix, such as
`mcp__loom__loom_read_context` in Claude. All input objects reject unknown fields. Text limits are
conservatively enforced in UTF-8 bytes; the published schemas also describe string limits.
Source revisions accept 40- or 64-character hexadecimal Git object IDs. The revision is recorded as
agent-supplied evidence, not independently verified against Git by the communication service.

| Tool | Required arguments | Optional arguments | Behavior |
| --- | --- | --- | --- |
| `loom_read_context` | None | `after_id` (nonnegative event ID), `limit` (1–20, default 10) | Assigned task metadata, baseline, up to 20 predecessor summaries, paginated project findings/requests |
| `loom_publish_finding` | `summary` (512), `source_revision`, `idempotency_key` (128) | `details` (4096) | Append a revision-tagged finding; return the recorded item |
| `loom_ask_question` | `question` (2048), `blocking` (boolean), `idempotency_key` (128) | None | Route a pending clarification to the operator |
| `loom_report_blocker` | `summary` (512), `source_revision`, `idempotency_key` (128) | `evidence` (4096) | Record a pending request that always blocks task completion |

Numbers in parentheses are maximum text lengths. Empty text is rejected. Context responses bound task
title/description and predecessor counts, return `truncated` and `next_cursor`, and include item IDs,
originating project/task/execution, kind, status, payload, answer, actor and event ID. Pass `next_cursor`
as `after_id` for the next page. Resolving a request assigns a new event ID, so a later incremental read
can observe the resolution. This is an event-ordered current view, not a historical snapshot query.

Each project can hold at most 1,000 context items. An identical mutation retry with the same key and
execution returns the existing item; different content or a different operation with that key returns
`idempotency_conflict`. A new execution has a new key namespace. Known errors include `unauthorized`,
`expired_scope`, `stale_execution`, `invalid_arguments`, `unknown_tool`, `context_limit_reached`,
`request_not_found` and `request_not_pending`.

Tool schemas are served by the domain boundary after scope validation. Workers cannot supply a project
or task selector to change their authority. Reads share findings/requests within the assigned project;
predecessor summaries are restricted to that task's dependencies. Context reads append an audit event
with the execution and returned item IDs. Mutations and resolutions also append events. No credential
is deliberately included in those events or tool results.

## Questions, blockers and resumption

An agent can call `loom_ask_question` with these tool arguments (not a full JSON-RPC envelope):

```json
{
  "question": "Should the parser reject unknown fields?",
  "blocking": true,
  "idempotency_key": "parser-policy-1"
}
```

The result is a context item with an `id`, `kind: "question"`, `status: "pending"` and `blocking: true`.
Pending means the question was recorded. It is not an answer, permission to proceed, or merge approval.
The existing notification service emits `context_requested` to the project's operator through its
configured adapter. The default adapter logs locally; it does not send email or chat messages.

Inspect and resolve requests from the operator CLI:

```sh
_build/default/bin/loom requests <project-id>
_build/default/bin/loom answer <request-id> "Reject unknown fields."
```

Both commands return JSON. Actor identity follows the existing single-user convention:
`LOOM_APPROVED_BY`, then `USER`. Resolution records the answer and actor, emits an event and notifies
the affected task. Repeating the identical answer and actor is idempotent; changing an already resolved
answer returns an error. A nonblocking question does not hold completion.

If a worker exits successfully with unresolved blocking requests, the task enters the new
`waiting_for_context` state instead of validation. Capacity is released when the execution finishes.
The public task view exposes pending request IDs; the overview/TUI attention view identifies the wait.
The operator can cancel the waiting task through the existing cancellation API/TUI.

Once all blocking requests are resolved, Loom schedules a **new execution** on the task worktree. It
preserves the previous execution history and consumes the existing retry policy; exhausting that
policy escalates to the operator. It does not resume the old CLI conversation. If an answer arrives
while the original execution is still running, the worker can retrieve it; a task with no pending
blockers follows the normal validation/review path on completion.

The guard prevents validation and merge from advancing past an unresolved blocker. It does not
immediately suspend the OS process or stop all file operations when a question is recorded. The prompt
instructs the worker to finish its turn; runtime timeout/cancellation remain responsible for runaway
processes. Model adherence is not relied upon for the completion gate.

## Trust, lifecycle and storage limits

Execution capabilities use random 256-bit tokens. Only hashes are retained in the context service;
each call checks expiry plus current execution, task and project status. Only running executions in
running tasks and active projects can call tools. Tokens cannot select another project, approve merges,
resolve questions or mutate the task graph through the MCP catalog.

This is still a **trusted local, single-user deployment**. The bridge uses the existing distributed
Erlang cookie, which grants node-level trust. Task capabilities narrow the exposed MCP operations;
they are not a sandbox against a malicious same-user process that steals environment credentials or
uses Erlang RPC directly. No HTTP authorization layer, multi-user identity system or untrusted network
service is introduced.

Records remain in ETS. A context-service restart loses scopes but retains records while the store lives;
a VM/store restart loses history. Provider descendants may outlive a closed runtime port; capability
revocation prevents further MCP calls, while reliable general descendant termination remains Phase 4
work. Test runners perform additional scratch-workspace cleanup. Findings include claimed source
revisions; automatic staleness evaluation across rebases is not implemented.

## Acceptance and current evidence

```sh
rebar3 eunit
rebar3 escriptize
rebar3 release
python3 scripts/run_mcp_acceptance.py
python3 scripts/run_mcp_acceptance.py --live --timeout 300
```

The default test creates a disposable Loom node, opens two actual escript stdio clients, discovers the
catalog, publishes a finding/question, resolves it through the operator CLI and verifies retrieval by
the second execution. It also runs real `opencode mcp list` without generation. The live test uses
Claude workers: producer publication and question, enforced wait, an exact fixture answer, a new
producer execution, then a dependent consumer reading the records and publishing an acknowledgement.

The live fixture has deterministic communication-evidence review and no coding/merge requirement.
It does not claim autonomous planning, cloud review quality or a new objective-to-merge coding pass.
The runner answers only its fixed test question after verifying that the task is waiting and capacity
has been released. It never answers arbitrary agent questions automatically.

Evidence is retained in private `/tmp/loom-mcp-*` directories: snapshots, blocked-state capture, worker
logs, OpenCode discovery output, wire results and successful `result.json`. Temporary scope files in
the wire fixture are removed during cleanup. See
[the Phase 3 acceptance record](../development/mcp-acceptance-2026-09-10.md) for measured results.

## Remaining Phase 3 work

- Supply bounded repository code, tests and project instructions to initial planning; the new context
  tool currently serves task metadata and shared records, not a repository search/read interface.
- Add authorized objective/planning scopes before project creation and a bounded planner tool loop.
  The current Claude planner disables tools; Ollama planning/review is still direct generation.
- Demonstrate a live OpenCode model consuming and publishing through MCP. Discovery passes, and the
  native protocol clients exercise tools, but the live model-based communication proof uses Claude.
- Route requests to the planner where appropriate, rather than only to the operator.
- Observe outcomes and propose bounded graph repairs without rewriting started/completed history.
- Verify objective-level acceptance criteria before declaring the overall objective satisfied.
- Add revision applicability rules, durable history and restart reconciliation as the workflow matures.

Optional future extensions include MCP resources/prompts, HTTP transport and other coding hosts.
No external MCP server installer or registry is required for the implemented local communication flow.
