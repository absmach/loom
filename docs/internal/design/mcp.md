# MCP design

The implemented worker boundary exposes four scoped tools over stdio. Operational
setup, tool purposes, and operator commands belong in the [MCP guide](../../mcp.md).
This document defines the internal wire and authority contracts.

## Ownership

```mermaid
flowchart LR
    Agent[OpenCode or Claude] -->|MCP stdio| Bridge[loom mcp]
    Bridge -->|Erlang RPC| API[loom_api]
    Operator[Operator CLI] --> API
    API --> Context[loom_context]
    Context --> Store[loom_store]
    Task[Task state machine] -->|Pending blockers| Store
    API -->|Resolution notification| Task
```

`loom_context` is supervised by `loom_sup`. It serializes scope checks, mutations,
and resolutions and stores context items and audit events through `loom_store`.
The bridge owns protocol lifecycle state; project state remains in Loom.

The coding client owns the bridge subprocess and its bidirectional stdio connection.
It does not reuse the one-shot input stream in `loom_runtime_local`, which supplies
EOF to command processes and combines their diagnostic output.

## Wire protocol

The bridge implements MCP **2025-11-25**, with `initialize`,
`notifications/initialized`, `ping`, `tools/list`, and `tools/call`. Only tools are
advertised. Resources, prompts, subscriptions, sampling, HTTP transport, long-running
MCP tasks, and newer protocol revisions are not implemented.

Requests are newline-delimited UTF-8 JSON, limited to 65,536 bytes per line. Oversized
input returns an error and closes the bridge. Stdout contains only protocol messages;
diagnostics use stderr. EOF closes the session. RPC calls have a ten-second timeout.

Tools return both text and structured results. Envelope/protocol failures use
JSON-RPC errors; domain failures use tool results with `isError: true`.

## Tool inputs and records

All input objects reject unknown fields. Text must be nonempty and is bounded in
UTF-8 bytes. Source revisions accept 40- or 64-character hexadecimal Git object IDs.
The service records that claim without independently inspecting Git.

| Tool | Required fields | Optional fields |
| --- | --- | --- |
| `loom_read_context` | none | `after_id`: nonnegative event ID; `limit`: 1–20, default 10 |
| `loom_publish_finding` | `summary`: 512; `source_revision`; `idempotency_key`: 128 | `details`: 4096 |
| `loom_ask_question` | `question`: 2048; `blocking`: boolean; `idempotency_key`: 128 | none |
| `loom_report_blocker` | `summary`: 512; `source_revision`; `idempotency_key`: 128 | `evidence`: 4096 |

Numbers on text fields are maximum byte lengths. Blockers are always blocking.
Each project holds at most 1,000 context items. Records identify project, task,
execution, kind, status, payload, answer, actor, and event ID.

Context reads include bounded assigned-task metadata, baseline, at most 20 predecessor
summaries, and a page of shared project findings/requests. Responses expose `truncated`
and `next_cursor`; the next request passes the cursor as `after_id`. Resolution
assigns a new event ID so incremental reads observe answers. This is an event-ordered
current view, not a historical snapshot query.

Identical mutations with the same key and execution return the existing item.
Different content or operation with that key returns `idempotency_conflict`.
New executions have separate key namespaces. Resolutions are idempotent only for
the same answer and actor; an already resolved answer cannot be changed.

Known domain failures include `unauthorized`, `expired_scope`, `stale_execution`,
`invalid_arguments`, `unknown_tool`, `context_limit_reached`, `request_not_found`,
and `request_not_pending`.

## Scope enforcement and injection

Capabilities are random 256-bit tokens; the context service retains only hashes.
Calls require an unexpired scope, a running execution and task, and an active project.
Tool schemas are served after scope validation. Clients cannot submit a task or
project selector. Predecessor summaries are limited to the assigned dependencies;
findings and requests are shared within the project.

The launcher requires a scheduler-issued execution ID, positive timeout no greater
than one hour, and an absolute escript path. It rejects complete `args` overrides.
OpenCode configuration injection preserves other content and server entries and
rejects a conflicting `loom` entry. Claude receives per-process MCP configuration
and tool permissions. No global settings or credential files are written.

The actual node, cookie, and execution credential travel in the process environment.
`ERL_FLAGS` is preserved if present; otherwise the bridge uses two schedulers. Scope
expires with the configured timeout and is revoked on adapter completion or owner
death. A context-service restart invalidates all scopes.

Reads append audit events containing execution and returned item IDs. Mutations and
resolutions append events too; credentials are not deliberately included in results
or audit records.

## Blocking and resumption

Successful worker completion checks pending blocking requests before validation.
A task with unresolved blockers enters `waiting_for_context`, and its execution
releases capacity. The public API exposes pending IDs and an attention item; waiting
tasks remain cancellable.

After all blockers resolve, the task schedules a new execution in its existing
worktree under the normal retry policy. Previous execution records remain intact;
exhaustion escalates. An answer delivered during the original execution can be read
there, allowing normal completion if no blockers remain. Nonblocking questions do
not hold the task.

Recording a blocker does not immediately interrupt the OS process. The enforced
state-machine gate prevents validation and merge; timeout/cancellation govern the
process. Worker prompt adherence is not relied on for this gate.

## Trust and storage limits

The deployment trusts the local user and distributed Erlang cookie. Scoped MCP
operations do not sandbox a same-user process that can read credentials or invoke
Erlang RPC directly. The tool catalog cannot resolve questions, approve merges, or
change the task graph.

A context-service restart loses scopes while records survive as long as the store
lives. A VM/store restart loses all records with ETS. General process descendants
may outlive runtime port closure; revocation blocks further MCP calls but does not
terminate those processes. Revision staleness across rebases is not evaluated.

See [Testing](../testing.md#mcp-acceptance) for reproduction,
[Validation history](../validation.md#mcp-communication) for the verified scope, and
[Phase 3](implementation-plan.md#phase-3-planning-and-feedback) for remaining work.
