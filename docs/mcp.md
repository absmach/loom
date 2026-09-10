# MCP: shared context and questions

Loom's optional Model Context Protocol (MCP) server lets a coding worker read shared
project context, publish findings, and ask the operator for missing information.
OpenCode and Claude workers can connect automatically when MCP is enabled.

The server is included in the Loom CLI. The coding agent launches `loom mcp` as a
stdio subprocess, which connects to the running Loom node. There is no separate
server to install or HTTP endpoint to configure. An Ollama inference server, if you
use one, serves the model and is separate from this connection.

## Enable MCP

Build the client with `rebar3 escriptize`, then add `mcp` to the worker options in
`planner.project_options`:

```erlang
worker_adapter => loom_adapter_opencode,
worker_options => #{
  timeout_ms => 300000,
  mcp => #{command => "/absolute/path/to/loom/_build/default/bin/loom"}
}
```

Use the absolute path to your built executable. `loom_adapter_claude` accepts the
same options. Apply them as described in [Configuration](configuration.md).

MCP is disabled by default. It requires a scheduler-issued execution ID and an
explicit positive worker timeout of at most one hour. A complete `args` override is
not allowed in MCP mode because it can replace the task instructions. The other
coding adapters currently reject MCP configuration.

Loom supplies the connection, credentials, and task instructions for each execution.
It injects OpenCode configuration through `OPENCODE_CONFIG_CONTENT`, preserving
other fields and servers; a conflicting `loom` entry is rejected. Claude receives
`--mcp-config` and permission entries for Loom's tools. Global agent settings are not
rewritten, and the agent's existing policy may still restrict access.

## Available tools

| Tool | Purpose | Inputs |
| --- | --- | --- |
| `loom_read_context` | Read assigned task metadata, baseline, predecessor summaries, and shared project findings and requests | Optional `after_id` and `limit` |
| `loom_publish_finding` | Share an observation tagged with a source revision | `summary`, `source_revision`, `idempotency_key`; optional `details` |
| `loom_ask_question` | Ask the operator for clarification | `question`, `blocking`, `idempotency_key` |
| `loom_report_blocker` | Record a problem that prevents completion | `summary`, `source_revision`, `idempotency_key`; optional `evidence` |

These are the server's tool names; a client may display an additional prefix.
Workers can read records shared within their project. The server supplies the task
and project scope; the worker cannot select a different project.

For example, an agent can ask a blocking question with these tool arguments:

```json
{
  "question": "Should the parser reject unknown fields?",
  "blocking": true,
  "idempotency_key": "parser-policy-1"
}
```

The result contains a request ID and `status: "pending"`. This means the question
was recorded. The configured notification adapter alerts the operator; the default
adapter logs locally.

An identical mutation retried with the same key in the same execution returns the
existing record. Reusing the key for different content produces a conflict.
`loom_read_context` returns `next_cursor` for pagination; pass it as `after_id` to
continue. Source revisions are recorded as the agent's claim and are not checked
against Git by the communication service.

## Answer questions and blockers

Inspect requests and answer a specific request using the IDs returned by Loom:

```sh
_build/default/bin/loom requests project-1
LOOM_APPROVED_BY=alice _build/default/bin/loom answer request-id "Reject unknown fields."
```

Both commands return JSON. The operator label comes from `LOOM_APPROVED_BY`, then
`USER`. Repeating the same answer with the same actor is idempotent; changing an
already resolved answer is rejected.

When a worker finishes successfully with unresolved blocking requests, its task
enters `waiting_for_context` before validation. The execution releases its worker
slot. The TUI highlights the wait, and the operator can cancel the task there.

After all blocking requests are answered, Loom schedules a new execution in the
same task worktree. This consumes the task's retry policy and preserves the previous
execution history. It starts a new agent session; it does not resume the previous
CLI conversation. Exhausted retries escalate to the operator.

An answer received while the worker is still running can be read by that worker.
If no blocking requests remain when it finishes, normal validation and review proceed.
A nonblocking question does not hold completion. Answering a request does not replace
validation, review, or supervised merge approval.

## Scope and limits

A blocker prevents the task from advancing to validation and merge, but recording
one does not immediately stop the running OS process. Worker timeout and cancellation
still control execution.

Connections are valid only for their assigned execution and expire or are revoked
when it ends. Do not reuse a previous worker's token or launch environment. The
server exposes no tool for answering questions, approving merges, or changing the
task graph.

Context records are stored in memory and disappear when the Loom node stops.
MCP tools currently serve task metadata and shared records; they do not provide
repository search or a planner tool loop. The deployment assumes the same trusted
local user as the rest of Loom.

See [Troubleshooting](troubleshooting.md#mcp-and-clarifications) for connection and
waiting-state problems. Maintainers can find the wire contract and enforcement
rules in the [internal MCP design](internal/design/mcp.md).
