# Loom — Propeller integration implementation plan

**Updated:** 2026-09-08
**Status:** Milestone 1 in progress — initial admission and expanded contract checks complete; durable Jobs and remote authorization pending.

## Progress checklist

**Full Loom–Propeller integration: NOT DONE.** Architecture documentation, initial JSON admission,
expanded schemas and pure semantic checks are complete. Milestone 1 is still incomplete.

Each row tracks a deliverable. **DONE** means implemented and verified for the stated scope.
**NOT DONE** includes work that is only designed, inspected or partially implemented.

| Status | Milestone | Deliverable |
| --- | --- | --- |
| **DONE** | 0 | Update the PRD and implementation plan for external Tito planning and Propeller execution |
| **DONE** | 0 | Archive superseded requirements and remove the temporary Tito–Loom PRD |
| **DONE** | 1 | Remove Loom's internal planner, Claude planner adapter and Markdown intake |
| **DONE** | 1 | Publish the initial JSON Plan schema and valid/invalid fixtures |
| **DONE** | 1 | Validate task graphs and create task processes without calling a model |
| **DONE** | 1 | Accept JSON plans through the CLI |
| **DONE** | 1 | Expose local HTTP plan submission and status queries |
| **DONE** | 1 | Reject malformed plans, duplicate JSON keys, invalid graphs and unsupported fields |
| **DONE** | 1 | Replay identical submissions and reject conflicting reuse while the in-memory store survives |
| **DONE** | 1 | Run the HTTP admission smoke client; pass regression tests and build the release |
| **DONE** | 1 | Publish expanded v1 schemas and valid/invalid fixtures for Plans, PlanDelta, results, artifacts and events |
| **DONE** | 1 | Define dependency outcomes, artifact references, units and terminal-state rules in the contract guide |
| **DONE** | 1 | Test pure graph/result checks and revision previews, including stale revisions and immutable history |
| **NOT DONE** | 1 | Separate repository/project context from Jobs; add execution snapshots and durable IDs |
| **NOT DONE** | 1 | Implement revision checks and idempotency that survives a Loom restart |
| **NOT DONE** | 1 | Authenticate remote submissions and enforce admission permissions |
| **NOT DONE** | 2 | Extend Proplets to run a coding harness with workspace isolation and process-tree cancellation |
| **NOT DONE** | 2 | Assemble and provision Loom, PostgreSQL, Propeller, Atom and FluxMQ in Compose |
| **NOT DONE** | 3 | Persist Jobs, executions, artifacts, approvals and events in PostgreSQL |
| **NOT DONE** | 3 | Recover execution ownership and reconcile ambiguous workload starts after failures |
| **NOT DONE** | 3 | Store bounded log tails with durable full-log references |
| **NOT DONE** | 4 | Submit, monitor and cancel Loom executions through Propeller |
| **NOT DONE** | 4 | Use common harness contracts across coding, testing, review and integration roles |
| **NOT DONE** | 4 | Authenticate execution observations and reject duplicate or stale results |
| **NOT DONE** | 5 | Replace the mandatory validation/review/merge pipeline with explicit graph tasks |
| **NOT DONE** | 5 | Resolve immutable artifacts and apply plan changes safely |
| **NOT DONE** | 5 | Bind publication approvals to exact revisions and artifacts |
| **NOT DONE** | 6 | Complete operational APIs, CLI/TUI controls, budgets and deployment runbooks |
| **NOT DONE** | 6 | Pass a real coding-harness workflow through the full Compose stack |
| **NOT DONE** | 6 | Pass restart, broker interruption, duplicate delivery, cancellation and budget tests on that stack |

**Latest verification (2026-09-08):** 128 EUnit tests passed; 12 JSON Schemas and 34 fixtures passed
offline structural validation. Escript and a fresh release build passed; retired planner beams were removed from generated artifacts. The earlier live HTTP admission smoke
passed; this contract phase adds no new HTTP execution support. Full Propeller execution remains untested.

**Next:** Implement durable Job/specification identity and transactional revision/idempotency storage,
then authenticated remote admission. Use the contract checks as prerequisites to acceptance; pure previews
do not commit revisions or allocate durable execution ownership.

Update this checklist, the detailed milestone checklist and verification evidence with every implementation
change. Change a row to **DONE** only after its stated scope is implemented and verified. Record blockers
explicitly; do not count investigation or design as completed implementation.

The [PRD v0.4](prd.md) defines Loom as a control plane for externally supplied JSON plans. Tito is developed entirely outside this repository in a separate Rust `tito` repository.
This plan ends with full Loom functionality and real Propeller integration; it does not include building Tito. This plan replaces the
[historical bootstrap plan](archive/bootstrap-implementation-plan.md).

## Existing implementation and disposition

The current repository is a working bootstrap, not the target architecture. It now accepts an initial JSON plan subset without a model call, runs agents locally, stores state in ETS, and automatically
runs validation/review/merge stages. The CLI/TUI uses distributed Erlang RPC. Historical test counts are
recorded in the archived plan and are not evidence that the new architecture is implemented.

| Existing area | Migration |
| --- | --- |
| `loom_planner`, `loom_objective`, planner behaviour/Claude adapter | Remove planning/intake; move structural graph validation into a model-free plan module |
| `loom_api:submit`, CLI objective submission | Replace primary contract with versioned JSON plan submission; explicitly retire old invocation |
| Task state machine, project coordinator/supervisors | Reuse coordination mechanisms; migrate run model to Job and add revision/outcome/artifact semantics |
| Scheduler and capacity manager | Keep dependency eligibility and admission; dispatch execution attempts through Propeller |
| `loom_runtime_local` | Retain only as an explicit development/test backend; production acceptance uses Propeller |
| Worker and OpenCode adapter | Separate harness invocation/result normalization from placement and execution monitoring |
| Dedicated review behaviour/Claude adapter/coordinator | Consolidate into common harness adapters, review role config and structured result validation |
| Built-in validation and merge coordinators | Replace mandatory pipeline with explicit test/integration/review/publish tasks and policy gates |
| Git/repository helpers | Reuse where appropriate; move physical workspace operations to execution environment |
| Store facade and ETS | Add durable transactions/queries and PostgreSQL; keep ETS for suitable tests |
| CLI, TUI, notifications and API snapshots | Adapt to Job/execution/event contracts without bypassing policy |

No source modules are deleted in the documentation milestone. Subsequent deletion follows replacement
of needed behavior and relevant regression tests; keeping obsolete code indefinitely is not the goal.

## Milestone 0 — Architecture and documentation (complete)

- [x] Adopt the Tito / Loom / Propeller / Proplet / FluxMQ / Atom responsibility boundary.
- [x] Specify JSON-only external plans, plan revisions and role-independent harnesses.
- [x] Bring Proplet workload extension, Compose, durable storage and recovery into the active plan.
- [x] Archive superseded bootstrap requirements and record the architectural decision.
- [x] Absorb the temporary `tito-loom-prd.md` into Loom's canonical requirements and remove that draft.

## Milestone 1 — Contracts and model-free submission (in progress)

Milestone 1 is partially implemented. JSON admission works; the full contract milestone is not complete.

Completed:

- [x] Publish an experimental initial Plan schema and valid/invalid graph fixtures.
- [x] Extract structural graph validation and materialize accepted plans without model calls.
- [x] Replace CLI Markdown submission with JSON input.
- [x] Add optional loopback HTTP submit/query endpoints and a deterministic admission smoke client.
- [x] Reject duplicate JSON keys, invalid graphs, unsupported fields/versions and conflicting plan identity reuse.
- [x] Replay identical submissions without duplicate runs while the in-memory store survives.
- [x] Remove internal planner supervision, Markdown intake and planner-specific adapters; migrate regression tests and operator instructions.

- [x] Publish full experimental Plan, PlanDelta, execution result, artifact and event-envelope schemas and fixtures.
- [x] Define dependency outcome predicates, input/output references, units and terminal-state rules in [the contract guide](../../contracts/README.md).
- [x] Add pure Erlang semantic checks for graph references, outcomes, result identities, complete outputs and revision previews; preserve historical specifications and require explicit downstream repair.

Remaining:

- [ ] Integrate revision checks into transactional acceptance and implement durable idempotency semantics.
- [ ] Separate Project/repository context from Job/run; add execution specification snapshots and durable IDs.
- [ ] Add authenticated remote admission and authorization checks for requested capabilities and policy.

The live [initial admission profile](../../contracts/plan-admission.v1.schema.json) still rejects
role/artifact/delta fields. The expanded contracts and pure checks do not yet upgrade its execution path. The current
HTTP listener is a loopback development interface. Admission smoke coverage does not establish full
execution or Propeller integration.

Acceptance: submit a valid JSON plan without Claude installed; receive Job/task identities; reject cycles,
unknown references, duplicate IDs/keys, unsupported schemas, unauthorized requirements and conflicting
idempotency reuse. Repeated identical submissions do not create duplicate Jobs.

## Milestone 2 — Propeller workload capability and Compose foundation (pending)

Cross-repository work belongs in `propeller` and `proplet` code, with an explicitly versioned contract.
Loom tracks the dependency; do not implement a second Proplet inside Loom.

- Inspect/pin compatible upstream revisions and existing Compose bootstrap/provisioning flow.
- Reuse `propeller/docker/compose.yaml` for Atom/FluxMQ and supporting services and
  `compose.propeller.yaml` for Manager/Proplet/proxy; document the external shared network and config paths.
- Add the Loom service and separate persistent Loom PostgreSQL database, health readiness, scoped identity
  provisioning, credential delivery, and actual broker topic/ACL mapping. Tito remains optional and absent.
- Extend the Wasm-oriented `StartConfig`/wire API to an explicit workload-kind contract. Preserve existing
  Wasm launch and tests. Advertise compatible runtime/resource capabilities for placement.
- Choose and implement one native-process or OCI runtime based on a demonstrated coding harness launch,
  writable workspace, output collection, enforceable isolation/limits and process-tree cancellation.
- Package the required agent/toolchain and workspace/artifact access in a reproducible Proplet image.
- Establish create/query/stop correlation, ambiguous-start reconciliation and log/result transport.

Acceptance: Compose config resolves; provisioned identities connect; a Proplet launches one real coding
harness against a scratch repository, returns artifacts, and stops all descendants on cancellation.
An unsupported workload capability is rejected. Existing Wasm execution still passes its required tests.
Starting stock Compose alone is not sufficient evidence for this milestone.

## Milestone 3 — Durable execution ownership and recovery (pending)

- Extend the store contract for transactions, compare-and-set versions, idempotency records, queries,
  event sequence/cursors and outbox/inbox processing; a generic ETS-style `put` interface is insufficient.
- Implement PostgreSQL schema/migrations for Jobs, revisions, task specs, executions, workload mappings,
  artifacts, reservations, approvals and events. Define mapping/import or explicit handling of legacy runs.
- Reconstruct active OTP coordination from durable state; make ownership and stale-result fencing explicit.
- Persist execution intent before submission; reconcile accepted-but-unrecorded Propeller starts using
  execution identity. Do not release uncertain reservations or resubmit blindly after transport timeouts.
- Persist bounded log tails plus references to full rotated/durable logs; eliminate unbounded full-output
  accumulation/result duplication in the production path.

Acceptance: inject crashes before/after workload submission and DB/event publication. Recovery finds the
same workload, duplicates produce no extra attempts or budget charges, and event replay is complete.
No claim of recovery based solely on restarting supervisors or using persistent broker sessions.

## Milestone 4 — Propeller execution backend and common harnesses (pending)

- Implement asynchronous submit/observe/query/cancel/result integration. The current blocking
  `run(Command, Args, Options)` alone is not an adequate remote lifecycle contract.
- Retain lightweight Erlang execution controllers correlated to durable records; agents run on Proplets.
- Separate role config, harness adapter and execution backend. Port OpenCode invocation/result support;
  consolidate Claude coding/review support through a common harness contract when added.
- Define code, test, review and integration result validators and permission templates; distinguish
  harness failure from a successful harness returning an adverse semantic verdict.
- Route authenticated observations through deduplicated state transitions. Publish authoritative events
  after commit. Preserve physical status separately from logical task acceptance.
- Keep Propeller workflow dependency evaluation and semantic retries out of the submitted Loom graph.

Acceptance: a deterministic fixture exercises all roles through one common harness contract; two tasks
run concurrently on compatible Proplets; real harness output/logs are observable; repeated/stale results
cannot overwrite newer attempts. The local backend is never selected as a silent fallback.

## Milestone 5 — Explicit DAG execution, artifacts and plan changes (pending)

- Replace mandatory per-task validation/review/merge transitions with role-neutral lifecycle and explicit
  integration/test/review/publication tasks. Preserve reusable Git and validation utilities.
- Resolve predecessor output references to immutable accepted artifact versions before dispatch.
- Implement success/semantic-outcome dependency predicates, skipped/blocked accounting, failure propagation,
  attention, bounded infrastructure retries and overall Job completion conditions.
- Apply PlanDelta transactionally with expected revisions, idempotency and task-state checks; record
  supersession/invalidation explicitly. Completed history remains immutable.
- Enforce artifact/revision-bound approval and expected target-head checks for publication. A planner's
  omission of a gate cannot override deployment policy.
- Retire dedicated planner/review pipeline remnants and update affected CLI/TUI/operator documentation.

Acceptance: fixture plan fans out, integrates exact outputs, reports failed tests, accepts a scripted
repair/retest delta and finishes. Reject a stale delta, cycle, modification of a running attempt and
unapproved publication. A recoverable task failure does not prematurely terminate the Job.

## Milestone 6 — Operations, budgets and full acceptance (pending)

- Expose JSON snapshots, paginated/cursor event replay, bounded log retrieval, artifact references and
  attention with typed reasons; update CLI/TUI clients.
- Enforce reservation-based concurrency and available budget controls; surface unknown usage and distinguish
  estimated admission from enforceable hard limits. Budget escalation is authorized separately from Tito.
- Implement pause admission, confirmed cancellation, approval expiry/invalidation and notification outcomes.
- Add operator deployment/runbooks: Compose startup and readiness, provisioning, backups/migrations,
  reconnect/reconciliation, explicit data reset and teardown without routine volume deletion.
- Select browser implementation separately when needed. The HTMX/Arizona prototypes were exploratory;
  their simulated screens do not demonstrate production integration or settle framework choice.

Acceptance: run the PRD's full fixture-driven workflow on Compose with a real coding harness. Exercise
Loom restart, broker interruption, duplicate delivery, cancellation, denied capability and exhausted
budget. Show no duplicate workload starts after ambiguous responses; ensure artifacts and replay survive.
Record commands, versions, failures and results. No production readiness claim based only on unit tests.

## External planner test driver (part of Loom acceptance)

This repository contains only the planner-facing contract, JSON fixtures and a small deterministic
command/script client. It does not contain a Tito implementation, reasoning harness or mock AI service.
The client submits a fixed plan, observes/replays events, submits a predefined repair delta, and issues
approval/cancellation commands through the same public interface a remote planner would use.

Build only enough of this client to exercise Loom. It must not implement its own scheduler, manufacture
successful workload results, or bypass Loom's API to mutate the database. Pausing/restarting the client
must demonstrate that Loom continues accepted work independently and that observations can resume.

Full acceptance uses actual Propeller, compatible extended Proplets, Atom and FluxMQ. Fakes remain useful
for focused fault-injection tests, but a mocked execution backend does not satisfy integration acceptance.
Tito can later replace this client from its own repository without changes to Loom's authority boundary.

## Sequencing and verification

Contracts precede integration. The Compose/runtime capability spike can proceed after the workload
contract is agreed; durable ownership must be in place before claiming reliable remote execution.
Do not wait for Tito to prove Loom. Use scratch repositories and deterministic harnesses for failure
injection, then one real harness for substrate acceptance.

Run relevant EUnit/integration checks for each source change, Propeller/Proplet tests in their repositories
for runtime extensions, JSON Schema fixture validation, Compose configuration/readiness checks, and the
end-to-end recovery scenarios above. Preserve useful bootstrap regression coverage while replacing tests
that encode retired architecture. Documentation-only work requires link/example/consistency checks,
not a claim that runtime tests prove features that have not yet been built.

## Deferred scope

Tito implementation is outside this repository’s scope, not a deferred Loom milestone.

Additional sandbox runtimes, persistent agents, rich memory,
arbitrary conditional expression languages, direct agent collaboration policy, learned model routing,
long-lived organizational hierarchy, multi-region HA and enterprise governance remain follow-up work.
