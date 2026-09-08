# Loom — Product requirements

**Version:** 0.4
**Updated:** 2026-09-08
**Status:** Accepted architectural direction; implementation pending

This document defines the target product. The [architecture guide](../architecture.md) describes the
code that exists today. The [implementation plan](implementation-plan.md) sequences the migration.
The [previous PRD](archive/prd-v0.3.md) is historical.

## 1. Product and responsibility boundary

Loom is an Erlang/OTP control plane that turns externally supplied agent plans into reliable,
observable execution. Its first use case is collaborative software engineering.

Loom accepts plans; it does not reason about objectives or generate task decompositions.

| Component | Responsibility |
| --- | --- |
| Tito — AI Marshal | Understand objectives, inspect context, produce plans, observe results, propose revisions, explain decisions |
| Loom | Validate plans, own Jobs and task state, resolve dependencies, admit executions, enforce policy/budgets, expose results |
| Propeller | Place workloads on compatible Proplets, allocate infrastructure resources, track workload lifecycle |
| Proplet | Launch, monitor and stop workloads through runtime adapters; manage physical execution environments |
| FluxMQ | Transport commands, observations, results and events; not the workflow database |
| Atom | Supply identities and authorization used by the platform and its broker/API boundaries |

Tito will be a separate Rust service in its own `tito` repository, with its own reasoning/tool harness.
Its implementation is outside this repository and is not a prerequisite for Loom completion. A model library such as Rig may support that harness;
Loom must not depend on its implementation, language, model or reasoning framework.

```text
Human / Tito / another planner
          | versioned JSON over HTTP
          v
        Loom <----> PostgreSQL
          |              authoritative Job state
          +----> Propeller ----> Proplets ----> workload / coding harness
          |                          |
          +<--------- FluxMQ <-------+  observations, logs, results
          |
          +----> JSON snapshots and replayable events ----> Tito / operator UI

Atom supplies identities and authorization to the relevant API and messaging boundaries.
```

These services do not have to join an Erlang cluster. Browsers and external planners use public APIs.
Loom alone owns agent-task eligibility and semantic retry decisions. Propeller owns workload placement;
its existing workflow/DAG features must not independently execute the same Loom graph.

## 2. Goals and non-goals

The first release of this architecture must:

- Accept a complete JSON task graph from a remote client without invoking a model.
- Execute independent tasks concurrently through Propeller, under explicit limits.
- Treat coding, testing, review and integration as task roles using common harness contracts.
- Preserve task identity across execution attempts and durable recovery.
- Expose bounded logs, immutable/versioned artifacts, structured outcomes and attention requests.
- Apply authorized plan revisions safely while other work may be running.
- Support cancellation, bounded retries, budget admission and human approval gates.
- Operate before Tito exists, using checked-in JSON fixtures and a deterministic test client.

Loom does not implement the Tito harness, a general compute scheduler, sandbox technology, message
broker or model-hosting service. Persistent organizational agents, learned model routing, multi-region
HA and arbitrary hierarchical agent organizations are later work. The model should allow future
non-coding tasks without making a general autonomous organization simulator an MVP requirement.

## 3. Domain model

| Resource | Meaning and ownership |
| --- | --- |
| Goal | User intent interpreted externally; Loom records the submitted objective and constraints |
| Plan | A proposed versioned task graph; not execution state |
| Job | Loom's durable accepted plan, graph revisions, task state, policy, budget and event history |
| Task | Logical work with stable planner-supplied ID, instructions, prerequisites and expected outputs |
| Execution | One attempt of a Task, with a unique Loom ID and an immutable task-specification snapshot |
| Agent definition | Role/capability requirements and configuration for a logical worker |
| Agent instance | The concrete identity/configuration assigned to an execution; ephemeral in the first release |
| Workload | Propeller's infrastructure resource, correlated with a Loom execution |
| Artifact | Immutable or versioned output with producer execution and content/location metadata |
| Approval | Authorized decision bound to a specific action, revision, artifacts and policy scope |

A repository/project is reusable context; a Job is one accepted plan/run against that context. Existing
`#project{}` records currently represent runs. Migration must explicitly map those to Jobs; renaming
records does not implement the new semantics.

The planner supplies logical task IDs. Loom assigns Job, Execution, Agent Instance and event IDs.
Physical nodes, PIDs, workload IDs, current statuses and retry counters are not planner input.

## 4. JSON plan contract

JSON is the sole initial plan interchange format. The [versioned contracts](../../contracts/README.md)
and valid/invalid fixtures now define the expanded wire format and executable semantic checks. The live
endpoint still accepts only the initial admission profile. The abbreviated illustration below omits
required identity, execution and completion fields; use the [complete fixture](../../test/fixtures/contracts/plan-valid.json)
for the full contract. Publishing contracts does not implement durable acceptance or execution.

```json
{
  "schema_version": 1,
  "plan_id": "add-task-cancellation",
  "revision": 1,
  "objective": "Allow operators to cancel running tasks.",
  "constraints": ["Preserve existing successful execution behavior."],
  "context": {"repository_ref": "repo-1", "base_commit": "commit-ref"},
  "tasks": [
    {
      "id": "implement",
      "role": "coder",
      "title": "Implement cancellation",
      "description": "Terminate the agent and release its resources exactly once.",
      "dependencies": [],
      "acceptance_criteria": ["Cancellation stops the execution and releases capacity."],
      "outputs": [{"name": "change", "type": "git-commit"}]
    },
    {
      "id": "review",
      "role": "reviewer",
      "title": "Review cancellation behavior",
      "description": "Inspect the change and report a structured review verdict.",
      "dependencies": ["implement"],
      "inputs": [{"task_id": "implement", "output": "change"}],
      "acceptance_criteria": ["Report findings and an accept, reject or revision_required verdict."],
      "result_schema": "review-result.v1",
      "outputs": [{"name": "review", "type": "review-result"}]
    }
  ]
}
```

Task contracts also support policy-controlled harness/model preferences, required capabilities,
execution requirements, priority, limits and retry policy. Use explicit numeric units for durations,
tokens and money (currency plus integer minor units); avoid ambiguous strings such as `5EUR` or `60m`.
Credentials are scoped references, never embedded secrets in plans or prompts.

Loom validates schema/version, duplicate IDs/JSON keys, references, acyclicity, task count, required
outputs, capability feasibility and policy before accepting a plan. Unknown executable capabilities
must produce a useful rejection or explicit waiting reason, not silently weakened isolation.
Acceptance creates a Job and graph revision atomically. Idempotent resubmission returns the same Job;
reusing an idempotency key with different content is a conflict.

## 5. Plan revisions and planner recovery

An initial Plan creates a Job. A PlanDelta proposes an atomic batch of graph/specification mutations.
Every delta carries a schema version, Job ID, expected current graph revision, idempotency key and
reason. Loom validates the complete resulting graph and policy, then commits all mutations or none.
Concurrent stale revisions return a conflict and current revision for the planner to reconsider.

- Pending tasks may be changed or removed only if references and graph validity remain satisfied.
- Starting/running executions retain the exact specification and input artifacts they started with.
  A revision must explicitly cancel/supersede work or add replacement tasks; it cannot rewrite it silently.
- Completed executions and artifacts remain historical facts. Replacement work identifies what it
  supersedes, and the delta explicitly invalidates or replaces affected downstream work.
- New dependencies cannot retroactively justify results produced from different inputs.
- Terminal Jobs do not reopen implicitly. Recovery within an active Job and creation of a new Job
  are explicit operations with distinct semantics.

Fine-grained editing tools may stage proposals, but graph-changing actions share this atomic delta path.
Tito cannot bypass policy by calling a lower-level task endpoint.

Tito may restart without stopping accepted work. Loom retains accepted plans, artifact references,
user constraints, supplied decision summaries and replayable events. Tito's own persistence or exported
session checkpoints retain any additional context required to resume reasoning. Execution authority
remains with Loom; planner clients checkpoint their event cursor and re-read Job state after gaps.

## 6. Lifecycle and dependency semantics

Target Job states: `created`, `running`, `waiting_attention`, `paused`, `completed`, `failed`, `cancelled`.
A recoverable semantic failure puts affected work in attention; it must not immediately make the Job
terminal while a planner or operator can still apply an authorized recovery. Independent work may
continue if policy permits. A paused Job stops new admission; pausing does not imply freezing arbitrary
OS processes. Cancel requests stop admission and initiate cancellation of active executions.

Target Task lifecycle:

```text
created -> blocked -> ready -> starting -> running -> completed
                       |          |           |
                       +----------+-----------+--> waiting_approval
                                  |           |
                                  +-----------+--> failed / cancelled
```

`waiting_approval` may be an admission gate or a requested action gate; the implementation must record
which continuation it authorizes. Execution suspension/resumption is capability-dependent. A harness
without safe suspension must gate the action before launch or use a separate gated task.
Retries create new Executions after policy authorization; history is retained. Cancellation is requested
first and confirmed only after the substrate reports termination or reconciliation establishes it.
Unknown workload status remains uncertain and consumes its reservation until reconciled.

Execution success means the harness finished and its result/artifact contract was satisfied; it is not
proof that the whole Job objective is correct. A completed review can report `revision_required`, and
a completed test task can report failed tests. These semantic outcomes gate dependent tasks or create
attention for replanning; they are distinct from a harness crash.

Dependencies require both an eligible predecessor outcome and resolvable declared artifacts. The default
requires successful prerequisites. Contract v1 must define typed predicates for review acceptance and
test success; arbitrary planner-supplied code is not evaluated as a dependency condition. Unmatched
conditions have explicit blocked/skipped outcomes so Jobs cannot hang or complete accidentally.

A Job completes only when all required active tasks, final acceptance conditions and publication gates
are satisfied. Auxiliary/optional tasks and superseded tasks have explicit completion accounting.
Failure propagation, bounded retry and operator/planner recovery must be visible in snapshots/events.

## 7. Worker roles, harnesses and result contracts

A reviewer is a worker. Role, harness, runtime and result schema are separate dimensions:

| Dimension | Examples |
| --- | --- |
| Role | coder, reviewer, tester, integrator, writer, analyst |
| Harness adapter | OpenCode, Claude Code, custom agent |
| Runtime requirement | native process, OCI, Wasm; supported by an advertised Proplet capability |
| Result contract | code artifacts, review verdict, test report, integrated commit |

Harness adapters prepare invocation and normalize output. They must not be duplicated for each role.
Role configuration supplies instructions, permissions, context and output schema. A role labelled
`reviewer` does not itself enforce read-only access; substrate/tool authorization must enforce it.

The common contract covers start, observe, cancel/terminate and result. Interactive input, pause/resume
and context injection are optional advertised capabilities, not universal requirements. Deterministic
build/test commands may use a command harness without an LLM. Result validation and policy stay in Loom.

Raw stdout is a log, not an authoritative completion message. Structured results identify schema,
Execution, task specification revision, outcome, artifacts, usage and error classification. A zero exit
status alone cannot approve code or authorize publication.

## 8. Workspaces, context, artifacts and integration

Each coding Execution gets an isolated writable workspace based on immutable repository/artifact inputs.
Loom owns logical workspace relationships and access policy; Proplets/runtime adapters implement checkout,
mounting, cleanup and filesystem isolation. A local path or Git worktree alone is not a sandbox.
Context is role-specific and referenced by identity/version; do not copy the full Job history into every
prompt. Keep execution, Job and project memory scopes explicit; long-lived agent memory is deferred.

Parallel coding tasks normally converge through an explicit integration task:

```text
coder-a --commit-a--+
                   +--> integrate --commit-c--> test --> review --> publish
coder-b --commit-b--+
```

Dependencies consume pinned artifacts. A coder's output need not already be merged into the target
branch before the integrator can start. The integrator resolves semantic conflicts and produces a new
artifact. Testing and review are explicit tasks. Loom enforces final approval and publication policy,
including the expected target-branch head, so a plan cannot bypass a required gate.

This replaces the mandatory per-task `validation -> review -> merge` pipeline. Existing Git utilities
and result validators may be reused by harnesses and policy enforcement; coordinators must not run a
second implicit workflow alongside the explicit graph.

Artifact metadata includes tenant, Job, Task, Execution, content identity/version, type, producer and
scoped retrieval location. Credentials expire with their authorized use. Task outputs are published only
once accepted for the current execution; late results from superseded attempts remain audit evidence.

## 9. Propeller and Proplet execution contract

Propeller is the primary production execution backend. Loom submits one workload per execution attempt
for the initial implementation and keeps a durable mapping from Execution ID to Propeller workload ID.
Loom's worker process monitors an execution; it is not itself the coding agent or a Proplet.

Extend Propeller/Proplets to support arbitrary workload types through explicit runtime adapters while
preserving existing Wasm behavior. Replace the Wasm-only launch assumptions with a discriminated
workload specification. Implement one coding-harness-capable runtime first; choose native-process or OCI
based on a concrete workspace/isolation/cancellation demonstration. Broader sandbox support is deferred.

Required workload contract:

- Executable/image/module identity and version, arguments, scoped environment/credential references.
- Working directory, immutable inputs, workspace/mount requirements and output locations.
- Runtime capabilities, resource limits, network/filesystem policy and placement requirements.
- Idempotent create/start correlation, query/list by execution identity, stop and terminal status.
- Incremental log delivery with stream identity/sequence, bounded buffering and artifact upload.
- Exit status and normalized result metadata, plus reconciliation after reconnect or service restart.
- Cancellation of the workload's process tree and cleanup of reservations/workspaces.

Proplets advertise capabilities; Propeller places only on compatible nodes. Proplets do not interpret
agent roles. A generic launcher must enforce its advertised limits; unsupported limits are reported.
Propeller may recover internal transport operations, but it must not independently retry semantic agent
work and create untracked attempts. A placement retry must not become duplicate execution.

The current local runtime may remain a development/test backend. It is not the acceptance substitute
for Propeller execution. Production behavior must not silently fall back to local execution.

## 10. Messaging, logs and events

FluxMQ transports workload observations and agent communication. Loom commits authoritative lifecycle
transitions after validating identity, execution attempt and current state. Agent messages are claims;
only Loom publishes accepted Job/task lifecycle events.

Use a versioned JSON envelope containing event/message ID, tenant, Job, Task, Execution, Agent Instance,
source, timestamp, correlation/causation IDs and payload. Committed Job events additionally carry a
monotonic per-Job sequence and graph revision. Provide cursor-based replay and a snapshot plus cursor
recovery path. Broker delivery order across topics is not a state-ordering guarantee.

Use at-least-once handling with deduplication for commands/results/lifecycle events; do not promise
end-to-end exactly-once execution. Do not retain actionable commands as current state. Separate logs
from lifecycle events and allow lossy telemetry only when explicitly acceptable. Persist lifecycle
changes and event-outbox entries together; publish/retry from the outbox. Record inbound identities
before applying effects so duplicates cannot complete a task or charge its budget twice.

Namespace and ACLs must be tenant/Job/Execution scoped. Define the physical topic mapping against Atom's
configured FluxMQ authorization scheme during integration; a logical `loom/{tenant}/...` namespace is
not assumed to work with Propeller's existing `m/{tenant}/c/{resource}/...` mapping without provisioning.
Agents receive narrow publish/subscribe rights, never unrestricted lifecycle authority.

Store bounded log tails in API snapshots and full logs in a bounded/rotated durable log or artifact
store. Distinguish stdout/stderr where the harness permits; identify merged streams explicitly. Tito
receives semantic events and log/artifact references, fetching details when needed rather than consuming
every stdout chunk as planning context. Direct agent-to-agent messaging is policy-controlled later work;
commands/results and operator/planner event delivery are the initial required paths.

## 11. Durability, retries, budgets and authority

PostgreSQL-backed storage and recovery are required for this architecture's acceptance. ETS remains a
test/development implementation, not a durable production store. Persist Jobs, plan revisions, task and
execution histories, workload correlations, artifacts, approvals, reservations and audit events.

After Loom restarts, rebuild active coordination and reconcile Propeller workloads before resubmission.
An ambiguous create response is resolved using the same execution/idempotency identity; never blindly
launch another workload. Fence stale attempts and competing controllers with durable ownership/version
checks. Preserve uncertainty during network partitions. A broker outage must not destroy Job state.

Classify infrastructure, harness, model, tool, timeout, invalid-result, policy, budget, dependency,
context and artifact failures. Automatic retries are bounded and limited to policy-approved classes.
Semantic changes to the plan belong to Tito or an authorized operator. Task specifications do not mutate
as a side effect of an infrastructure retry.

Loom controls concurrency and budget admission; Propeller controls physical allocation. Reserve budget
and capacity before submission and settle/release them idempotently when execution is reconciled.
Distinguish hard limits enforced by a substrate/provider from estimated cost admission. Missing token or
cost telemetry is `unknown`, not zero. Tito may request a budget increase, but cannot grant itself one.

All API actions have authenticated identities and authorized scopes. Atom supplies platform identities;
Loom checks domain permissions and approvals. Approval is bound to concrete action/artifact/revision
and expires or is invalidated when those change. Persist who requested and authorized it.

## 12. API and operator interface

The external boundary is HTTP/JSON plus SSE or WebSocket events. Initial operations include submit plan,
get/list Jobs, inspect graph/task/execution/artifacts/logs, replay events, apply PlanDelta, request retry,
cancel/pause/resume a Job, cancel a task, and approve/reject gated actions. Standardize validation,
conflict, authorization and unavailable-substrate error responses. Domain mutation semantics must match
whether called by Tito, a CLI, a browser or a test client.

Tito is developed subsequently. A fixture client must exercise the entire API first. Free-text objective
submission and conversational planning belong to Tito; Loom's UI can accept JSON plans and observe Jobs
without Tito. Direct operator controls must remain usable when Tito is unavailable.

Retain CLI/TUI as clients of the public control-plane boundary during migration. A browser operations UI
should expose Job graph/status, active executions, placement, log tails, artifacts, budgets and attention.
Cowboy with server-side templates and HTMX and Arizona were prototyped separately; selecting the browser
framework is a later implementation decision, not a prerequisite for the Propeller integration. UI code
must not bypass API/policy or introduce a second scheduler.

## 13. Development deployment

Docker Compose is the initial reproducible development/integration deployment. Reuse Propeller's existing
`docker/compose.yaml` base stack (Atom, its PostgreSQL database, FluxMQ and supporting services) and
`docker/compose.propeller.yaml` workload stack (Manager, Proplet, proxy). The latter expects the shared
`propeller-base-net` network to exist. Pin compatible upstream revisions and image versions.

Add Loom and a dedicated Loom PostgreSQL database/credentials with persistent volumes. Reuse upstream
service configuration through a documented composition/override strategy rather than maintaining a
second divergent Atom/FluxMQ stack. Account for relative config/certificate paths, health readiness,
tenant/channel/identity provisioning and broker ACLs. Do not assume starting containers provisions usable
application identities. Keep secrets out of committed examples.

Compose deploys the services; it does not by itself give Proplets arbitrary-workload or per-task sandbox
support. The extended Proplet runtime must be packaged into a compatible image with its required coding
harness and tooling. Preserve data on normal shutdown; destructive reset is explicit. Tito is an optional
later service and must not gate this stack's startup or integration tests.

## 14. Acceptance and later scope

Loom acceptance is independent of Tito. A checked-in JSON plan and a small deterministic command client
stand in for any remote planner and must demonstrate:

1. Start the Compose foundation and provision scoped access; register compatible Proplet capabilities.
2. Submit a plan without invoking any planner/model inside Loom; return a durable Job ID.
3. Run two independent coding tasks concurrently through Propeller in isolated workspaces.
4. Integrate pinned outputs, run tests/review through common role-configured harnesses, and expose artifacts.
5. Apply one authorized PlanDelta after a semantic failure; reject duplicate/stale/invalid deltas.
6. Enforce configured concurrency, supported budget limits and final publication approval.
7. Cancel a running execution and confirm termination/cleanup; reject stale completion messages.
8. Restart Loom and interrupt broker connectivity; reconcile existing workloads without duplicate starts,
   recover events/results, and complete the required graph with an auditable outcome.

Use deterministic harness fixtures for control-plane failure tests and at least one real coding harness
for end-to-end substrate acceptance. Do not label the integration complete based only on mocks.

The test client also pauses/restarts and resumes from an event cursor while Loom continues accepted work.
It uses public APIs only and supplies predetermined plans/revisions, never simulated successful Propeller
results. This repository does not implement Tito, an LLM planning harness or a separate mock planner service.
Full Loom functionality and actual Propeller integration are the immediate delivery objective.

Tito development and its goal-to-plan acceptance belong to the external Tito repository.
Later Loom platform scope includes additional sandbox
runtimes (OCI if not first, Kata, Firecracker), persistent agents, richer project memory, model routing,
controlled agent collaboration, hierarchical delegation distinct from dependency graphs, and wider
multi-tenant governance. No layer acquires another layer's authority implicitly.
