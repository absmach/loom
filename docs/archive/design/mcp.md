# MCP design

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

The stdio boundary exposes separate catalogs: three read-only repository tools for
planning and four shared-context tools for workers. Operational setup, tool purposes,
and operator commands belong in the [MCP guide](../../tools.md).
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

## Planning scopes

`loom_planner` captures a Git revision and bounded tree index before invoking an
adapter. The objective receives an initial file listing and available root project
instructions; only the adapter receives the private snapshot containing local paths
and object IDs. The Claude adapter obtains a monitored planning capability before
project/task creation. No fake running execution is needed.

`loom_repository_context` implements `loom_list_files`, `loom_read_file`, and
`loom_search_repository`. Its tool schemas define input limits and reject unknown
fields. Reads use committed blob IDs; search uses the immutable revision and literal
pathspecs. Regular files only are eligible: links, submodule entries, unsafe path
names, and untracked files are excluded. Git environment variables that could redirect
the repository or object store are cleared, and replacement objects are disabled.
No worktree content, textconv, pager, or shell expansion is used.

The index is limited to 1 MiB, readable files to 64 KiB, returned text/listing bytes
to 8 KiB per call, and search to 100 eligible files. Listings and reads return
continuation positions. Search reports partial coverage, including skipped large
files. Each Git port has a four-second deadline and bounded output collection; a
short-lived owner contains late port messages. These bounds do not provide an OS sandbox.

Session defaults are 32 calls, 128 KiB of successful response JSON, and five minutes.
Configuration is bounded to 128 calls, 1 MiB, and one hour. Invalid or denied calls
consume the call budget; discovery does not. Results exceeding the remaining byte
budget are withheld. Expiry is checked before and after repository operations.
Runtime timeout can shorten the scope, and the Claude CLI also has a turn bound.

The catalog cannot mutate shared worker context, answer questions, or approve merges.
Owner death, explicit revocation, and context-service restart invalidate the token.
Only the owner can finish the session and retrieve its audit summary; an expired
session fails. The adapter revokes in an `after` block on every exit path.

The project and `plan_validated` event retain baseline and bounded call evidence;
credentials and returned file contents are omitted. A changed configured Git reference
invalidates the plan before project creation. Execution worktrees retain their normal
base/dependency rules; their actual base commits remain separate execution evidence.

## Worker tool inputs and records

All input objects reject unknown fields. Text must be nonempty and is bounded in
UTF-8 bytes. Source revisions accept 40- or 64-character hexadecimal Git object IDs.
The service records that claim without independently inspecting Git.

| Tool | Required fields | Optional fields |
| --- | --- | --- |
| `loom_read_context` | none | `after_id`: nonnegative event ID; `limit`: 1–20, default 10 |
| `loom_publish_finding` | `summary`: 512; `source_revision`; `idempotency_key`: 128 | `details`: 4096 |
| `loom_ask_question` | `question`: 2048; `blocking`: boolean; `idempotency_key`: 128 | `recipient`: `operator` (default) or `planner`; planner requires blocking |
| `loom_report_blocker` | `summary`: 512; `source_revision`; `idempotency_key`: 128 | `evidence`: 4096 |

Numbers on text fields are maximum byte lengths. Blockers are always blocking.
Each project holds at most 1,000 context items. Records identify project, task,
execution, kind, status, payload, answer, actor, and event ID.

Context reads include bounded assigned-task metadata, baseline, at most 20 predecessor
summaries, and a page of shared project findings/requests. Responses expose `truncated`
and `next_cursor`; the next request passes the cursor as `after_id`. Resolution
assigns a new event ID so incremental reads observe answers. This is an event-ordered
current view, not a historical snapshot query.

Consumed findings include an `applicability` object with `status`, `reason`,
`source_revision`, `target_revision`, and `scope: committed_repository_tree`.
Worker reads target the captured execution baseline (falling back to the task
baseline); repair and objective acceptance use their captured repository snapshot.
Loom resolves both complete commit IDs in that repository before checking their
relationship. The conservative statuses are:

| Status | Evidence |
|--------|----------|
| `verified` | The commits are identical (`same_revision`), or the source is an ancestor and both complete repository trees are identical (`unchanged_tree`) |
| `stale` | The source is not an ancestor in available history (`source_not_ancestor`), or an ancestral source has a different tree (`repository_changed`) |
| `unknown` | A repository, revision or commit object is unavailable, or verification hits its deadline/output budget |

An unmerged sibling finding cannot become verified just because its revision was
tagged or its files resemble the target. Ancestry alone does not establish
applicability after a tree change. Findings have no declared path scope, so any
tree change conservatively requires fresh inspection. Verification covers committed
repository state at the reported target, not uncommitted edits or the semantic
truth of an agent's prose. Missing source or target IDs are represented as `null`.
Publication preserves the agent's original claim; applicability is recomputed for
each consumer and worker read events retain the returned verification evidence.
Checks share a 1.5-second batch budget with 250 ms per Git command and 512 bytes of
command output; findings beyond those limits explicitly remain `unknown`.

Identical mutations with the same key and execution return the existing item.
Different content or operation with that key returns `idempotency_conflict`.
New executions have separate key namespaces. Resolutions are idempotent only for
the same answer and actor; an already resolved answer cannot be changed.

Known domain failures include `unauthorized`, `expired_scope`, `stale_execution`,
`invalid_arguments`, `unknown_tool`, `context_limit_reached`, `request_not_found`,
and `request_not_pending`.

## Scope enforcement and injection

Capabilities are random 256-bit tokens; the context service retains only hashes.
Worker calls require an unexpired scope, a running execution and task, and an active project.
Tool schemas are served after scope validation. Clients cannot submit a task or
project selector. Predecessor summaries are limited to the assigned dependencies;
findings and requests are shared within the project.

The worker launcher requires a scheduler-issued execution ID, positive timeout no greater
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

## Planner clarification ownership

`loom_question_coordinator` subscribes to project task transitions and considers
only pending blocking planner questions on waiting tasks. A project has one active
attempt, a configurable total question limit, and a deadline. Disabled configuration
defers requests immediately without generation. The optional planner adapter
`clarify/2` receives the objective, task, question, and an immutable repository
snapshot pinned to the waiting task's baseline; it returns a structured answer or
operator deferral. Claude can inspect through the existing read-only planning scope.

`loom_context` serializes claims and completions. A claim records an event version,
owner monitor, deadline, and task baseline. Only the claiming process can complete
that version. A successful answer still requires an active project, a waiting task,
and an unchanged baseline. Operator resolution invalidates the claim. Deadline,
owner death, service restart, malformed output, or adapter failure cannot invent an
answer: the request stays pending and is routed to the operator. Each question is
attempted once, and earlier attempts count against the project limit.

Successful answers are recorded as `resolved_by: planner`, then notify the task's
existing context-resumption path. Retry exhaustion and supervised merge approval
remain enforced by their existing owners. Attempt and escalation events are
retained; successful answer inspection evidence is retained up to 8 KiB, with explicit omission above
that limit. Planner intent to defer permissions and product decisions is a prompt
contract; the structural boundary exposes no approval, graph mutation, or write tool.

The coordinator stops its Erlang job on timeout, task transition, or shutdown.
The local runtime guard cleans up the job’s OS descendants when its Erlang caller
stops; forced termination triggers asynchronous cleanup.

## Repair planning boundary

`loom_repair_coordinator` uses the optional `replan/2` callback after execution,
validation, or review failure. Its package includes recent histories, the objective,
current graph, and shared findings/resolutions. The repository snapshot targets the
failed worktree's committed HEAD, rather than the original execution baseline;
changing that reference during generation invalidates the result. Shared findings
include the conservative revision-applicability evidence described above; stale or
unknown claims require fresh inspection against that snapshot.

Claude repair may use the existing read-only planning scope. It receives no worker
mutation, graph-editing, or approval tool. The structured response goes to the core,
where `loom_repair` validates it and the project coordinator applies task instructions
and bounded follow-up graph changes. Repair evidence is retained in task history.

One repair job per project shares worker capacity and reported-cost budget admission;
the deadline includes queueing. Project/task limits, task-state/version checks,
cancellation, and operator escalation constrain continuation. This differs from
question clarification, which uses its own planning capacity. See
[adapter contracts](../../internal/adapters.md#clarification-and-repair-callbacks) and
the retired standalone repair configuration (in Git history) for the
response shape and limits. The local runtime guard cleans up descendants after
caller death; crash-time capacity ordering still needs reconciliation.

## Objective assessment boundary

After all current tasks integrate, `loom_acceptance_coordinator` invokes optional
`assess/2` against the integrated target revision. Claude can inspect that snapshot
through the same read-only planning tools. Its capability cannot approve a merge,
edit the graph, or mutate worker context. The core rejects a changed target before
accepting the result.

The core requires a report for every original criterion. A successful,
revision-matched `loom_read_file` call supplies a `repository:<path>` evidence ID;
file listings and failed reads do not. Reports can also cite supplied task evidence.
The core validates coverage and references, while the assessment's semantic judgment
remains the model's responsibility. Unmet criteria can produce bounded follow-ups;
unknown criteria escalate to the operator, and follow-ups retain their merge gates.

Assessment uses shared worker capacity and reported-cost budgets, with a deadline
covering queueing and generation. Round checks and cancellation reject late results.
The complete response protocol and retained evidence are in
[Objective assessment callback](../../internal/adapters.md#objective-assessment-callback);
operator settings are in the retired standalone objective-acceptance configuration (in Git history).

## Trust and storage limits

The deployment trusts the local user and distributed Erlang cookie. Scoped MCP
operations do not sandbox a same-user process that can read credentials or invoke
Erlang RPC directly. The tool catalog cannot resolve questions, approve merges, or
change the task graph.

A context-service restart loses scopes while records survive as long as the store
lives. A VM/store restart loses all records with ETS. Local runtime control-pipe
closure triggers descendant cleanup; revoking an MCP scope alone does not stop
the coding process. Finding applicability uses the committed revision checks
above; it does not infer semantic equivalence across rewritten history.

See [Testing](../../internal/testing.md#mcp-acceptance) for reproduction,
[Validation history](../validation.md#mcp-communication) for the verified scope, and
[Phase 4](implementation-plan.md#phase-4-reliability-and-recovery) for remaining work.
