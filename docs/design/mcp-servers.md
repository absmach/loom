# MCP servers and agent communication

**Status on 2026-09-10: design only. Loom does not implement or launch an MCP server.**

The accepted product direction is to expose Loom context, findings, questions and blockers to coding
agents through MCP. The [PRD](prd.md#agent-communication-through-mcp) establishes that direction;
[Phase 3](implementation-plan.md#phase-3--close-the-loop-with-the-built-in-planner-not-done) tracks delivery.
This document develops the design and its acceptance criteria. Proposed tool names, payloads and
deployment arrangements below are not existing APIs or configuration keys.

## What exists today

| Component | Current behavior | Is it a Loom MCP server? |
| --- | --- | --- |
| `loom_api` | Erlang functions for submission, queries and operator actions | No |
| CLI/TUI transport | Distributed Erlang RPC to the release node | No |
| Coding adapters | Launch an external coding CLI with a task prompt and runtime settings | No |
| Claude planner/reviewer | One structured generation with tools disabled by default | No |
| Ollama integration | HTTP model generation, without an agent tool loop | No |
| Live snapshot observer | Test-only Erlang process that writes JSON snapshots | No |
| Findings/questions/blockers interface | Requirements in the PRD | Not implemented |

There is no `loom mcp` command, MCP endpoint, registered Loom tool catalog, release listener or
configuration block to enable. `rebar.config` contains no MCP dependency. The existing store has no
dedicated shared-finding or clarification-request API. Review findings in a review result are not yet
a shared knowledge interface for other agents.

An external coding CLI may support MCP independently or inherit the operator's own configuration.
Loom does not currently discover, provision, scope or verify those connections. The Claude live fixture
uses `--strict-mcp-config` with no supplied server configuration and limits tools to native
Read/Edit/Write/Bash. Its successful run is not MCP evidence. The Phi-4 Bash call was also a native
OpenCode tool invocation, not an MCP call.

## What an MCP server means here

MCP connects an agent application (the **host**) through an MCP **client** to a **server** that exposes
context and operations. For this design, OpenCode or another coding CLI is the host; the planned Loom
interface is the server. The model proposes tool calls, and the host handles protocol exchange and
tool execution. One host can connect to several servers. See the official
[MCP architecture](https://modelcontextprotocol.io/docs/2026-07-28/learn/architecture).

Three roles must stay distinguishable:

| Role | Example | Ownership in the proposed system |
| --- | --- | --- |
| Loom communication server | Task context, findings, questions, blockers | Loom owns the records, authorization and routing |
| External integration server | Repository hosting, issue tracker or documentation service | The external service owns its data and credentials; use is separately configured |
| Model inference service | Ollama or a cloud generation API | Produces model responses; it is not the communication server |

The accepted requirement concerns the first role. It does not require installing a collection of
third-party servers, another LLM, or one independent control plane per worker. Workers should exchange
information through Loom's records so the planner and operator can observe the same history.

## Proposed placement in the standalone architecture

```mermaid
flowchart LR
    Operator[Operator CLI / TUI] -->|Existing Erlang RPC| API[loom_api]
    Worker[Coding CLI host] --> Client[MCP client in host]
    Client -. Proposed MCP transport .-> Boundary[Loom MCP boundary]
    Boundary -. Scoped operations .-> Core[Loom context and request services]
    Core -. Records and events .-> Store[loom_store]
    Core -. Findings and outcomes .-> Planner[Built-in Erlang planner]
    API --> Coordinators[Existing workflow coordinators]
    Core -. Questions and blockers .-> Coordinators
```

Dashed edges are future work. The MCP boundary should translate protocol requests into Loom-owned
operations. Scheduling, graph repair, retries, approval and merge remain responsibilities of the
existing control plane. Calling a tool must not let a worker directly rewrite ETS or approve its own
merge. New domain operations and storage contracts are needed; the current `loom_api` alone does not
provide the four communication operations.

### Transport and packaging choices

MCP defines stdio and Streamable HTTP transports. A stdio server reads requests on stdin and writes
protocol responses on stdout; diagnostics belong on stderr. Streamable HTTP uses an HTTP endpoint.
These are protocol choices, not evidence that Loom already supports either one.
Sources: [stdio](https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/stdio),
[Streamable HTTP](https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http).

| Candidate | How it could work in Loom | Work and tradeoffs |
| --- | --- | --- |
| Local stdio bridge per agent host | The coding CLI launches a small bridge that forwards scoped operations to the running Loom node | Fits subprocess discovery; requires bridge lifecycle, scope binding and a protocol-clean stdout |
| Loopback Streamable HTTP | The release supervises a listener serving several hosts | Shared endpoint; requires listener lifecycle, per-request authorization, transport validation and cleanup |

**Neither candidate is selected yet.** A local stdio bridge is a reasonable first experiment, provided
the selected CLIs support it. A separate bridge process would still be part of the standalone Loom
deployment; it should not own a second copy of project state.

The existing `loom_runtime_local` cannot be reused unchanged as an MCP stdio connection manager. It
closes child stdin and combines stderr with stdout for one-shot commands. A long-running protocol
connection needs bidirectional I/O and separate diagnostics. If the coding CLI owns the MCP client and
bridge lifecycle, Loom can keep using its one-shot worker launcher, but must still inject connection
configuration and verify shutdown behavior.

### Protocol compatibility

The implementation must choose and document the MCP revisions supported by the tested coding CLIs.
The published 2026-07-28 documentation describes discovery and request metadata differently from older
initialization-based revisions. Do not mix their lifecycle envelopes or assume that a CLI supports the
newest revision. Check actual discovery, tools and results against the selected version. The
[current architecture reference](https://modelcontextprotocol.io/docs/2026-07-28/learn/architecture)
and the [2025-11-25 protocol overview](https://modelcontextprotocol.io/specification/2025-11-25/basic)
are versioned references; Loom currently claims compliance with neither.

## Proposed initial tool catalog

MCP tools have names, descriptions and JSON input schemas; clients discover and invoke them using
`tools/list` and `tools/call`. Structured output schemas can describe results. The following names and
fields are Loom design proposals, not names mandated by MCP. Source:
[MCP tools](https://modelcontextprotocol.io/specification/2026-07-28/server/tools).

| Proposed tool | Required behavior | Example input fields | Example result fields |
| --- | --- | --- | --- |
| `loom_read_context` | Read relevant task/project context, predecessor results, findings and resolved requests within a bounded response | `topics`, `after_event_id`, `request_ids`, `limit` | `baseline_revision`, `items`, `next_cursor`, `truncated` |
| `loom_publish_finding` | Record a discovery, its source and the revision to which it applies | `summary`, `details`, `source_revision`, `paths`, `idempotency_key` | `finding_id`, `event_id`, `recorded_revision` |
| `loom_ask_question` | Create a clarification request routed to the planner or operator | `question`, `blocking`, `recipient`, `idempotency_key` | `request_id`, `status`, `event_id` |
| `loom_report_blocker` | Record a reason the assigned task cannot proceed and arrange resolution | `summary`, `evidence`, `source_revision`, `idempotency_key` | `blocker_id`, `status`, `event_id` |

Scope should come from the authorization bound to the execution, not from a model choosing a
`project_id` in tool arguments. If identifiers are exposed as selectors, the server must check them
against that scope. A planning run before project creation needs its own objective/planning identity;
it must not gain unrestricted access merely because no task ID exists yet.

Schema design should specify required fields, maximum sizes, allowed values, pagination, revision
format and error results. Unknown fields and invalid input should fail before any record changes.
The final limits remain an implementation choice; they must be enforced on the server, not only
described to the model. A minimal tool list also matters for small models: the Phi-4 investigation
showed that tool descriptions alone can consume a substantial part of the context budget.

### Illustrative question and result

These are **proposed tool arguments and application data**, not a complete JSON-RPC wire example and
not executable configuration. The eventual MCP envelope must follow the chosen protocol revision.

```json
{
  "question": "Should the parser preserve unknown fields or reject them?",
  "blocking": true,
  "recipient": "planner",
  "idempotency_key": "clarify-parser-policy-1"
}
```

```json
{
  "request_id": "question-42",
  "status": "pending",
  "event_id": "event-117"
}
```

`pending` means Loom recorded the question. It does not mean a human answered, an approval was granted,
or execution should continue through the uncertainty. Later context retrieval could return:

```json
{
  "request_id": "question-42",
  "status": "resolved",
  "answer": "Reject unknown fields and include their names in the error.",
  "resolved_by": "operator",
  "event_id": "event-124"
}
```

These are proposed Loom request states; they are not existing task-state atoms or an implementation
of MCP's optional long-running task facilities. The first implementation can use short tool calls
that return request identifiers and bounded context reads for later resolution.

### Tools, resources and prompts

Start by making the four operations usable from the tested agent hosts. Read-only project or task
snapshots could additionally become MCP resources; reusable guidance could become MCP prompts.
Those are optional extensions to this design, not prerequisites for the initial four tools. Resource
identifiers, subscription support and prompt templates have not been chosen. The protocol distinguishes
resources for context from executable tools; see [MCP resources](https://modelcontextprotocol.io/specification/2025-11-25/server/resources).

## Questions, blockers and agent-to-agent communication

The planned lifecycle is:

1. An authorized worker records a finding, question or blocker through its Loom connection.
2. Loom records the originating objective/project/task/execution, source revision and event identity.
3. Loom routes the request to the responsible planner or operator and exposes it in the public view.
4. Blocking requests affect scheduling/execution policy through a coordinator. A prompt saying
   “stop” is not sufficient enforcement.
5. The responsible actor records a resolution. Loom makes it retrievable and decides whether to
   continue independent work, resume via a supported host mechanism, or start a subsequent execution.
6. The next eligible worker/planner receives relevant resolved context, including revision applicability.

Example: worker A discovers that an interface cannot support worker B's planned change. A publishes
the relevant source paths and revision, then reports the dependency problem. Loom makes the evidence
available to the planner and to B when permitted. The planner may propose repair work, but only Loom's
graph validation and workflow policy can admit that change. The MCP response itself does not edit the DAG.

MCP notifications do not guarantee that an LLM consumes an unsolicited update or resumes a stopped
coding session. Host behavior must be tested. The initial requirement can be met by retrieving a
resolution through context reads or including it in a subsequent session, as specified in the PRD.
The current worker runtime has no generic interactive “resume” mechanism.

## Scope, history and failure semantics

The following are required properties of the future Loom boundary, not current access controls:

- Bind every operation to a permitted execution or planning identity and role. Revalidate active scope
  for requests arriving after cancellation, completion or restart; stale credentials must not remain valid.
- Permit workers to publish their own evidence and read relevant shared context. Limit planner/reviewer
  operations by role. Operator approval, arbitrary shell execution and direct graph mutation are outside
  the proposed initial worker catalog.
- Store source revisions and relevant paths with findings. Retain old records when the base changes and
  mark their applicability; do not silently treat a stale discovery as current repository truth.
- Make mutating retries idempotent within their authorized scope. Reject reuse of an idempotency key
  with different content. Audit attempts and resolutions without creating duplicate questions.
- Treat a timeout as uncertain delivery until a retry or lookup establishes the result. Return distinct
  structured outcomes for invalid input, denied scope, unavailable Loom, stale execution and capacity limits.
- Bound tool payloads, context responses, request lifetimes and retry counts. Report truncation and
  pagination so missing context is visible rather than silently discarded.
- Route mutations through domain services and `loom_store`. Existing ETS persistence does not survive
  a VM restart; a first ETS-backed prototype must state that limitation and invalidate orphaned requests.

For a bridge using Erlang RPC, the node cookie authenticates the bridge to the node; it does not identify
or authorize a worker task. A trusted boundary must enforce the narrower task capability. For HTTP,
the selected transport's authorization and origin requirements must be implemented before exposing
the endpoint. Do not place credentials in generated prompts, tool results or evidence logs.

Repository context and external tool responses are evidence supplied to an agent, not authority to
change Loom's approvals or scope. A finding cannot approve a merge or cancel another project. This
boundary preserves the existing separation between agent tool permissions and supervised integration.

## Adapter configuration and discovery work

No provider-specific MCP configuration example is runnable today. Each adapter integration must:

1. Resolve the selected CLI version's supported protocol/transport and server registration format.
2. Create per-execution connection configuration with the correct scope, role and lifetime.
3. Preserve unrelated operator configuration and remove only the temporary entries/files it created.
4. Expose the permitted Loom tools with concise descriptions and session instructions about when to use them.
5. Verify actual discovery and one real invocation; process startup or authentication alone is insufficient.
6. Record call outcomes, disconnection and cleanup without leaking credentials.

OpenCode workers and planning sessions are the initial targets in the implementation plan. Claude's
planner currently disables tools, so adding a server entry without changing its bounded planning
contract would not supply usable repository investigation. Ollama's current planner/reviewer modules
have no host-side tool loop at all. Other coding CLIs need their own discovery and authorization tests;
a pass for one provider cannot establish support for the others.

The existing `extra_args` and `runtime_options.env` hooks can carry launch configuration in a future
implementation. Their existence does not mean Loom manages server lifetimes or validates scope today.
No general server registry, installer or external-service connection manager is part of this change.

## Delivery and acceptance checklist

| Stage | Evidence required before calling it implemented |
| --- | --- |
| Domain contract | Validated context/finding/request APIs, scoped identities, idempotency, revision tracking and events |
| Protocol boundary | Chosen revision and transport; compliant discovery, schemas, results and error behavior |
| Lifecycle | Startup, cancellation, disconnect, expiry and cleanup without orphan servers or reusable stale scope |
| OpenCode integration | Real worker discovers Loom tools and publishes a finding through MCP |
| Context propagation | A dependent worker and/or planner retrieves that finding with the correct source revision |
| Clarification | A question or blocker receives a visible, retrievable resolution; waiting never counts as approval |
| Workflow enforcement | Blocked work cannot bypass validation, review, capacity or supervised merge rules |
| Recovery boundary | Restart behavior is explicit; eventual durable implementation preserves requests and deduplicates retries |

Deterministic tests should exercise malformed inputs, cross-project access, role restrictions, stale
execution, duplicate mutations, unavailable server, pagination and oversized results. Transport tests
must cover protocol framing and version compatibility. A separate live fixture should require an MCP
finding and a resolved clarification, not merely file edits or a native Bash call. Keep the existing
coding acceptance fixture so failures in coding and communication remain distinguishable.

Outstanding decisions are transport/packaging, supported protocol revisions, domain storage shape,
operator resolution commands/UI, payload limits, credential issuance and revocation, and a tested
resume/restart strategy. Documentation of those choices is preparatory work; Phase 3 remains incomplete
until the live communication and bounded replanning criteria pass.
