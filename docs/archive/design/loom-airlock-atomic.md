# Loom, Airlock and Atomic

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

> Implementation checkpoint: S2–S6 service/runtime primitives are delivered. The
> [S7 record](s7-atomic-integration.md) now supersedes historical “not implemented”
> assessments below: Atomic's delivery boundary and SQL receiver exist, while live
> generation/publication adapters, Airlock version alignment and cutover remain open.

**Status:** Accepted target architecture; initial application HTTP API implemented, worker and Atomic integration pending
**Updated:** 2026-10-04
**Decision:** [ADR 0012](../../internal/decisions/0012-atomic-as-loom-service-client.md)

Loom and Airlock form a shared execution platform for distributed agentic
applications. **Atomic calls that platform through APIs and retires its own
orchestrator.** Loom owns workflow scheduling and recovery; Airlock supplies
execution sessions; Atomic owns its product behavior, data and authorization.

This document is the canonical integration design. The
[current architecture](../../internal/architecture.md) describes shipped Loom behavior.
[ADR 0009](../../internal/decisions/0009-shared-loom-service.md) defines the general service
requirements; [ADR 0010](../../internal/decisions/0010-airlock-agent-execution.md) defines the
execution adapter boundary. The initial application API is documented in
[`loom_server`](../../../packages/loom_server/README.md). Worker/gateway contracts
below remain unimplemented. The [backbone feature plan](backbone-feature-plan.md)
tracks the reviewed sequence and remaining acceptance gates.
The [complete implementation programme](loom-completion-plan.md) additionally
sequences the full API surface and older archive, recovery, tracing, HA and product
integration work; initial Atomic cutover retains the single-owner deployment profile.

The [competitive research and product direction](agentic-infrastructure-competition.md)
explains the agent infrastructure focus, relevant alternatives and recommended
priorities. Its comparison hypotheses are separate from implementation guarantees.

## Target deployment

```mermaid
flowchart TB
    User["Builder"] --> Atomic["Atomic API and UI"]
    Other["Other agentic applications"] --> Service
    Atomic <-->|"Submit, query, events, cancel"| Service
    Dash["Scoped Loom dashboard"] --> Service
    subgraph Platform["Shared execution platform"]
        Service["Loom service: authenticated public APIs"]
        Service --> Engine["Loom coordinator: scheduling and recovery"]
        Engine --> LoomDB[("Loom PostgreSQL")]
        Engine <-->|"Durable dispatch and completion"| Workers["Execution workers and Airlock adapter"]
        Workers --> Airlock["Airlock runners and model gateway"]
        Airlock --> Sandboxes["Sandboxed agents and tools"]
    end
    Workers <-->|"Authorized product operations"| Domain["Atomic domain APIs"]
    Atomic --> Domain
    Domain --> AtomicDB[("Atomic PostgreSQL")]
    Domain --> Objects["Source and build artifacts"]
    Workers <-->|"Scoped artifact access"| Objects
    Airlock <-->|"Entitlements, attribution and usage delivery"| Domain
    Airlock --> Models["Model providers"]
```

These are responsibility boundaries, not a requirement for a separate process
for every box. Initially use one Loom coordinator owner with separate workers.
Airlock is a library supervised by execution hosts; a separate public Airlock
service is not required. Product-specific workers may be deployed by Atomic or by
the platform. Their workflow authority still comes from Loom.

The network boundary allows independently deployed applications and workers.
It does not establish coordinator high availability, multi-region execution or
production tenant isolation. Preserve the current single-owner recovery model
until a different profile is implemented and qualified. Runtime isolation comes
from the configured sandbox and network enforcement; Airlock's Host runner is
for development and supplies no isolation.

## Responsibility and data ownership

| Concern | Target owner |
| --- | --- |
| Workflow dependencies, scheduling, attempts, retries, deadlines and recovery | Loom |
| Durable workflow state, command receipts, progress, gates and execution evidence | Loom PostgreSQL, accessed through Loom APIs |
| Dispatch, worker heartbeat and completion delivery | Loom execution protocol and worker adapter |
| Sandbox sessions, commands, streams and workspace transfer | Airlock and configured runner |
| Model credential custody and proxy enforcement | Airlock gateway host, with scoped credentials and policy integration |
| Users, app permissions, entitlements and billing policy | Atomic |
| Generation instructions, verification criteria and candidate acceptance | Atomic operation implementations |
| Versions, publication pointers, app-mutation fences and business effect receipts | Atomic PostgreSQL, accessed through Atomic APIs |
| Source bundles, builds and product artifacts | Atomic's object storage; Loom retains authorized references |
| Global/application execution quotas and routing | Loom, using configured limits and Atomic entitlement/admission decisions |
| Managed app backends and live-preview routing | Atomic and its workspace controller; separate from generation orchestration |

Neither side reads or writes the other's private tables. Atomic can keep a local
projection of progress for its UI, but that projection cannot claim jobs, decide
attempt retries or finalize Loom workflow state. Atomic committing a verified
version is a domain operation; Loom recording the workflow outcome is orchestration.

## Atomic changes and removals

The inspected baseline is Atomic `00cf778d50c6c92777ecd7b496e06f4731c01a45`
and Airlock `b0712c66fe2cb3cec98af1b58300314e03e129ea` (2026-09-25).
The following paths are relative to those repositories and identify change sites,
not completed edits.

| Existing Atomic code | Target treatment |
| --- | --- |
| `apps/atomic/lib/atomic/orchestration/jobs.ex` | Replace generation/publication job lifecycle calls with a Loom client; retain request correlation and domain audit as needed |
| `orchestration/jobs/dispatcher.ex` and `orchestration/jobs/reconciler.ex` | Remove for migrated work; retire once no legacy or other unmigrated callers remain |
| `orchestration/execution.ex` | Move generic attempt lifecycle, heartbeats, deadlines and infrastructure retries to Loom and its worker adapter |
| `generation/session.ex` | Extract product generation, source handling and verification into operations invoked by Loom |
| `orchestration/leases.ex` | Move generic lease grants and fencing to Loom; retain local transactional mutation-grant enforcement and receipts in Atomic, with acknowledged handover |
| `orchestration/admission.ex` and `orchestration/budget.ex` | Move execution capacity and run budgets to Loom; preserve entitlement rules and per-call spending admission in Atomic policy APIs |
| `apps/atomic/lib/atomic/gateway.ex` | Replace dependence on Atomic-owned attempts with trusted Loom identity mapping and Atomic attribution/entitlement APIs |

Paths abbreviated to `orchestration/` and `generation/` above live under
`apps/atomic/lib/atomic/`. Removal follows a caller audit; unrelated deletion,
workspace or preview lifecycle code is not automatically obsolete.

Keep Atomic's source reconstruction, provider conversation state, draft-preservation
rules, schema/isolation checks, build/browser verification and authorized version
promotion. These define the product. Publication remains a separately authorized
workflow submitted to Loom. Atomic need not adopt Loom Code's generic coding graph.

Model bounded repair as an explicit workflow policy using supported graph and
continuation semantics, or as bounded logic inside one product operation with
retained progress. In the latter case it cannot independently create infrastructure
attempts, reset the Loom budget or declare the workflow complete. The precise
operation decomposition is an implementation decision, not an assumed new engine
feature.

## API contracts to implement

Use HTTP/JSON and SSE with the independent `loom_client` package. Initial application
routes are implemented in `loom_server`; the worker protocol remains to be specified.
The first contract slice must cover these operations and semantics:

| Boundary | Required contract |
| --- | --- |
| Atomic → Loom | Submit a pinned workflow version with an trusted-scope idempotency key (application/tenant/resource in the initial API); retry the same request after a lost response and receive the same workflow identity; reject changed payloads under the same key |
| Atomic ↔ Loom | Query state, observe events from a durable cursor, reconnect, request cancellation and submit authorized gate decisions |
| Workers ↔ Loom | Scoped registration/routing; dispatch acknowledgement; current attempt authority; ownership renewal; durable completion receipt; inspection and cancellation reconciliation |
| Workers → Atomic | Idempotent domain commands with trusted app/account mapping, operation identity, current mutation grant and explicit preconditions |
| Gateway ↔ Loom / Atomic | Check current execution authority, resolve attribution, admit spending and deliver durable usage records with stable call identities |

Register versioned workflows and allowed operations through trusted deployment
configuration. Dispatch selects an authorized implementation; it does not load
arbitrary executable code uploaded by an API caller. Derive scope from authenticated
application/worker identities, not from an untrusted tenant field. The dashboard
uses those same authorized control and query boundaries.

Retain application request, workflow, step, attempt, execution generation, Airlock
session and domain operation identities separately. Atomic's existing attempt
lookup expects UUIDs; do not assume Loom identifiers can be substituted directly.
The adapter needs a durable mapping and an explicit public authority query.

## Generation and publication flow

```mermaid
sequenceDiagram
    actor User as Builder
    participant Atomic as Atomic APIs
    participant ADB as Atomic PostgreSQL
    participant Loom as Loom service
    participant Worker as Execution worker
    participant Airlock as Airlock sandbox
    User->>Atomic: Request generation
    Atomic->>ADB: Commit authorized request and submission intent
    Atomic->>Loom: Submit with stable request key
    Loom-->>Atomic: Durable workflow identity
    Note over Atomic,Loom: Lost reply: redeliver the same key, do not create another run
    Loom->>Worker: Dispatch attempt and execution generation
    Worker->>Atomic: Obtain authorized app-mutation grant
    Atomic->>ADB: Serialize grant and advance app fence when required
    Worker->>Airlock: Restore source and execute product operations
    Airlock-->>Worker: Output, candidate and verification evidence
    Worker->>Atomic: Commit candidate with grant, preconditions and operation ID
    Atomic->>ADB: Check authority and commit version plus receipt atomically
    Atomic-->>Worker: Stable domain receipt
    Worker->>Loom: Report completion with evidence and receipt
    Loom-->>Worker: Durable completion acknowledgement
    Loom-->>Atomic: Workflow event with replay cursor
    Atomic-->>User: Show verified candidate
    User->>Atomic: Request authorized publication
    Atomic->>Loom: Submit separate publication workflow
    Note over Atomic,Loom: Publication uses the same fenced domain-effect protocol
```

Atomic's submission outbox retries transport delivery of the original request.
It is not a scheduler. Product effects commit with their receipts in Atomic's
transaction. If a commit succeeds but its reply is lost, the worker queries or
replays the original operation identity and returns the same receipt to Loom.
Artifacts must be durably stored and verified before Atomic promotes their
references; Loom completion alone cannot publish an app.

## Authority, fences and recovery

Loom will own the generic resource-lease mechanism. Atomic still stores and checks
its current mutation grant transactionally; moving grant allocation does not create
a distributed transaction. Revoke/activate acknowledgements must complete before
a successor can mutate. See W6 in the reviewed backbone plan.

There are two different fences:

- **Execution generation:** Loom determines which worker owns an attempt. Ownership
  replacement invalidates the prior execution grant and its gateway token.
- **App-mutation fence:** Atomic serializes writes to an app, including conflicting
  workflows and other authorized writers. Each accepted mutation checks this fence
  and current business preconditions inside the domain transaction.

Do not replace the second with a Loom instance-owner token. A read of remote
attempt status followed by a local write has a race. The implementation must
specify a durable handover protocol: revoke or supersede Atomic's mutation grant
before a successor can mutate, reject stale grants in Atomic's transaction, and
reconcile in-flight accepted effects by receipt. This contract is a prerequisite
to cutover; a signed token alone does not solve revocation.

```mermaid
flowchart TD
    Dispatch["Loom dispatches explicit attempt identity"] --> Execute["Worker executes through Airlock"]
    Execute --> Effect["Atomic commits effect and receipt"]
    Effect --> Reply{"Completion reply received?"}
    Reply -->|"Yes"| Record["Loom records terminal evidence"]
    Reply -->|"No"| Unknown["Retain uncertain outcome and original budget"]
    Unknown --> Inspect["Inspect original dispatch and domain receipt"]
    Inspect --> Found{"Authoritative outcome?"}
    Found -->|"Committed"| Record
    Found -->|"Still running or unknown"| Unknown
    Found -->|"Confirmed safe to retry"| Policy["Loom applies retry policy and fences replacement"]
    Policy --> Dispatch
```

A replacement attempt has its own identity linked to the original; retransmission
of the same dispatch retains the original identity. Airlock session attachment
recovers access to a session, not necessarily the exit status or effect of a prior
command. Persist dispatch/session bindings and command outcome evidence; unresolved
effects remain uncertain rather than becoming automatically retryable.

Current Loom remote submission can suspend a workflow after a running acknowledgement.
It is not yet a general continuously driven remote-worker lifecycle. The service
must implement durable completion and supervised inspection/continuation behavior
through supported public contracts. No adapter may silently modify engine tables.

Cancellation acceptance records intent. Workers request stop, revoke applicable
authority and report observed cleanup; a cancellation response is not proof that
external execution stopped. Reconcile committed effects before choosing a final
outcome. Resume/retry does not grant a fresh copy of the original budget.

Airlock's gateway must consult authoritative attempt state and ownership fences.
An Atomic UI projection or stale cache cannot authorize model calls. Define the
failure behavior when authority cannot be checked; do not continue spending on
unknown authority. Preserve Atomic's per-call entitlement checks as well.

`Airlock.ModelGateway.Host.record_model_call/1` currently ignores callback return
values and catches exceptions. A delivery queue after this callback cannot recover
a report lost before durable capture. Billing-grade integration needs a durable
capture point, stable call IDs, retryable delivery and idempotent settlement, with
an explicit unknown-usage policy. This may require an Airlock change. Loom evidence
and Atomic's billing ledger must not count duplicate deliveries as new calls.

## Migration and scheduler removal

```mermaid
flowchart LR
    Prepare["1. Build service APIs and deterministic worker"] --> Integrate["2. Extract Atomic operations and client"]
    Integrate --> Route["3. Persist owner for each new request"]
    Route --> Old["Existing Atomic-owned jobs drain"]
    Route --> New["Selected new jobs run only in Loom"]
    Old --> Gate{"All affected callers migrated and legacy work settled?"}
    New --> Gate
    Gate -->|"Yes"| Remove["4. Remove replaced Atomic orchestration"]
    Remove --> Target["5. Atomic and second app use shared platform"]
```

Persist the routing decision before dispatch and keep it stable on request replay.
Old work keeps its original owner until terminal effects, cleanup and billing
settle. New Loom-owned work never enters Atomic's claim/retry queues. Route
cancellation and observation to the recorded owner during the transition.

If cutover must pause, stop admitting new Loom requests or change routing for
future requests. Do not hand an active or uncertain Loom-owned generation back to
Atomic's scheduler. Reuse its original workflow identity and reconcile it.

The removal gate includes generation and publication, plus any other callers of
the shared Atomic execution machinery. Remove obsolete supervision children,
dispatchers, reconcilers and lifecycle APIs; retain historical audit records and
necessary domain receipts. Temporary compatibility code needs an explicit removal
condition. The completed architecture has no Atomic generation orchestrator.

## Bounded delivery and validation

| Slice | Deliverable | Focused evidence |
| --- | --- | --- |
| 1. Service contract | One coordinator; authenticated submission, queries, events and worker contracts | Deterministic workflow through a separate client and worker; duplicate submission and forbidden scope |
| 2. Airlock adapter | Durable identity/session mapping, authority, completion and cancellation | Deterministic coding and non-coding operations; lost reply, worker loss and observed stop |
| 3. Atomic generation | Product operations, mutation protocol, receipts, policy and usage bridge | One representative generation and verification; stale mutation rejected; effect replay and usage deduplication |
| 4. Cutover and removal | Generation/publication via Loom; drain and delete replaced scheduler | Existing request keeps its owner; new request uses Loom; authorized publication and no legacy claim path |
| 5. Shared-platform check | Second small independent client and operational packaging | Same contracts with separate credentials; scoped visibility, quota behavior and bounded restart/restore check |

Run targeted deterministic checks for the changed boundary. Reuse existing engine,
storage and product verification evidence where applicable; this work does not
reopen PG-6 or call for a new broad migration validation campaign. No billable
model calls or large load matrix are necessary for the initial integration checks.
Broader deployment claims need separate evidence under ADR 0009.

## Remaining implementation decisions and limits

Complete the worker protocol, operation boundaries, artifact access protocol and authority handover contract before their
respective slices. Specify fair capacity admission and durable model-usage capture;
Atomic's current account/global admission cannot be replaced with a local worker
count. These are concrete implementation tasks, not reasons to retain its scheduler.

Atomic currently requires one `all` VM for managed workspaces, one active workspace
controller and worker-local preview routing. Moving generation to Loom does not
remove those constraints. Keep preview and managed backend lifetimes independent
of a generation attempt, and plan distributed preview routing separately if needed.
Embedded Loom remains supported. Multi-node coordinator failover, public SaaS,
FluxMQ/Propeller, arbitrary runtime code loading and replacement of Atomic's managed
workspace controller are outside this first integration.
