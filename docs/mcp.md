# MCP: shared context and questions

Loom's optional Model Context Protocol (MCP) server lets a coding worker read shared
project context, publish findings, and ask the operator for missing information.
The Claude planner can also use read-only repository tools before tasks exist.
Each connection receives the tools permitted by its planning or worker scope.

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

## Enable repository-aware planning

When `planner.project_options.repo_path` is configured, Loom supplies the planner with
the committed file index and root `AGENTS.md`, `README.md`, and `CONTRIBUTING.md` files
when present. Context uses the configured `base_ref`, defaulting to `HEAD`.

To let the Claude planner inspect implementation and tests through MCP, add this
map to `planner.adapter_options`:

```erlang
mcp => #{
  command => "/absolute/path/to/loom/_build/default/bin/loom",
  timeout_ms => 300000,
  max_calls => 32,
  max_output_bytes => 131072
}
```

The command must be the absolute path to the built client. These are the default
session limits: five minutes, 32 tool calls, and 128 KiB of returned JSON across calls.
The planner runtime's timeout can shorten the session. Configurable ceilings are
one hour, 128 calls, and 1 MiB. Complete `args` and `extra_args` overrides are rejected
in planning MCP mode; native tools are disabled and only this MCP configuration is loaded.

| Planning tool | Purpose | Inputs |
| --- | --- | --- |
| `loom_list_files` | List regular files at the planning revision | Optional `prefix`, `after`, and `limit` (1–100) |
| `loom_read_file` | Read committed UTF-8 text | `path`; optional `start_line` and `limit` (1–200 lines) |
| `loom_search_repository` | Search literal text in committed files | `query`; optional path `prefix` |

Reads use immutable Git objects, so uncommitted changes, untracked files, symlinks,
and submodule contents are excluded. Paths are repository-relative. File reads are
limited to 64 KiB files and 8 KiB of text per response; use `next_line` to continue.
File listings return `next_cursor`, passed as `after`. Search covers at most 100
eligible files per call and reports truncation and skipped large files; narrow the
prefix when needed. Repository indexes exceeding 1 MiB are rejected explicitly.

Loom records the baseline revision and tool-call evidence with the project. If the
configured Git reference changes during planning, submission fails so it can be
retried against fresh context. Task execution still uses its normal worktree and
dependency rules; the planning revision is evidence of what the planner inspected.

The planning scope expires or is revoked when planning finishes. It cannot publish
worker findings, ask worker questions, approve merges, or edit the repository. The
planner can instead return a structured intake clarification; its tool scope is
revoked before Loom waits for the operator. Answer through the
[intake CLI](cli.md#clarify-an-objective-before-execution). Ollama planning receives
the initial context and recorded answers but remains direct generation without MCP tools.

## Worker tools

| Tool | Purpose | Inputs |
| --- | --- | --- |
| `loom_read_context` | Read assigned task metadata, baseline, predecessor summaries, and shared project findings and requests | Optional `after_id` and `limit` |
| `loom_publish_finding` | Share an observation tagged with a source revision | `summary`, `source_revision`, `idempotency_key`; optional `details` |
| `loom_ask_question` | Ask for clarification | `question`, `blocking`, `idempotency_key`; optional `recipient` (`operator` or `planner`) |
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
continue. A finding's source revision is retained as the agent's claim. When read,
its `applicability` reports `verified`, `stale`, or `unknown` against the consumer's
captured committed baseline. Verification requires resolvable commits, source ancestry,
and an identical repository tree. An unmerged source or changed tree is stale;
unavailable evidence or exhausted verification time is unknown. The result identifies
both revisions and a reason. It checks revision compatibility, not whether the claim
is true or applies to uncommitted edits. Repair and acceptance planners receive the
same annotations for their own repository snapshots.

## Answer questions and blockers

For a blocking technical question about the existing objective or code, workers can
set `"recipient": "planner"`. This requires `"blocking": true`; nonblocking planner
questions are rejected. Omitted recipients default to `operator`, and blockers
always require an operator.

The [question planner configuration](configuration.md#planner-clarification) enables
automatic clarification after the worker finishes and the task waits for context.
The planner reads the task's committed baseline and returns either an answer or a
reason an operator must decide. Permissions, product choices, scope changes, and
insufficient evidence must be deferred to the operator. A planner answer cannot
approve a merge or change the task graph.

Disabled configuration, exhausted question limits, errors, and deadlines leave the
request pending, route it to the operator, and record the reason. Requests expose
`recipient`, `planner_status`, `planner_reason`, and bounded `planner_evidence`.
An operator may answer during an attempt; the late planner result cannot overwrite
that answer. Cancelled tasks cannot be resumed by planner results.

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
Worker connections expose shared task context; planning connections expose the
read-only repository tools above. [Automatic repair](configuration.md#automatic-repair-and-replanning)
can use those planning tools to inspect the failed worktree's committed HEAD. The
planner returns a structured decision; the core validates and applies graph changes.
MCP itself exposes no graph-mutation or approval tool. The deployment assumes the
same trusted local user as the rest of Loom.

See [Troubleshooting](troubleshooting.md#mcp-and-clarifications) for connection and
waiting-state problems. Maintainers can find the wire contract and enforcement
rules in the [internal MCP design](internal/design/mcp.md).
