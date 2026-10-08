# Loom product architecture

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

**Status:** Architecture accepted in [ADR 0004](../../internal/decisions/0004-embedded-engine-and-public-interfaces.md);
implementation includes [native contracts, isolated instances and read-only workflow facades](embedded-contracts-v1.md).
The Elixir SDK, Loom Code and embeddable dashboard are implemented. Dashboard
D3–D5 are qualified for their documented recovery, workload and bounded-control
profiles; see [D5 qualification](../d5-qualification.md). D6 is complete for the
[generic evidence profile](../d6-qualification.md); the agreed three-item follow-up is also implemented and qualified.
Broader product integrations remain planned. The agentic
AI infrastructure direction is agreed; market differentiation and future extensions
require validation.
**Storage implementation (2026-09-25):** [ADR 0011](../../internal/decisions/0011-postgresql-single-durable-store.md)
is implemented: PostgreSQL is the only durable runtime, including embedded use.
The [transition](postgresql-transition.md) is closed for its revised development
scope. Mnesia remains only in isolated pinned legacy tooling. See
[current architecture](../../internal/architecture.md) for implemented behavior; proposed
service and product integrations below remain future work.
**Date:** 2026-09-16
**Product evolution (2026-09-21):** [ADR 0009](../../internal/decisions/0009-shared-loom-service.md)
accepts a shared Loom service alongside embedded deployment; implementation and
service qualification are pending.
**Execution integration (2026-09-22):** [ADR 0010](../../internal/decisions/0010-airlock-agent-execution.md)
selects Airlock for later sandboxed agent execution and evidence collection through
a host adapter. Loom retains generic workflow and dashboard contracts; implementation
and integration qualification are pending.
**Atomic service direction (2026-09-25):** [ADR 0012](../../internal/decisions/0012-atomic-as-loom-service-client.md)
selects Atomic as an API client of Loom plus Airlock. Atomic's replaced orchestration
is removed after cutover; business authorization and transactional app-mutation
fences remain in Atomic. See the [integration design and diagrams](loom-airlock-atomic.md).

**Agent-first direction (2026-10-05):** agents are the primary workflow authors and
operators. Maximally easy authoring, validation, testing, deployment and diagnosis
is a foundational product requirement. The [platform PRD](loom-platform-prd.md)
owns AF-01–AF-10; [W19's plan](agent-authoring-plan.md) starts alongside S2c and is a
release gate. Humans retain intent, authority and oversight. The
[complete programme](loom-completion-plan.md) records the now-shipped service and
S2b workers; dated pending-service statements below describe earlier checkpoints.

This is the canonical overview of the agreed architecture, SDK, dashboard and
product integration direction. [ADR 0004](../../internal/decisions/0004-embedded-engine-and-public-interfaces.md)
records the decision; [embedded integration requirements](embedded-loom.md) specify
the engineering contracts and failure tests. The original
[Lydian and Synth briefs](integration-briefs/README.md) are retained as inputs.

### Reading guide

- [Product direction and engineering principles](#product-direction-and-engineering-principles)
- [Product evolution: shared Loom service](#product-evolution-shared-loom-service)
- [Public architecture and terminology](#public-architecture-and-terminology)
- [How the five products integrate](#ownership-and-integration-across-our-products)
- [Elixir SDK](#loom-elixir-sdk)
- [Dashboard and repository layout](#dashboard-direction)
- [Storage and correctness](#storage-and-correctness-baseline)
- [Adapters, plugins and coding separation](#adapters-plugins-and-workflow-packs)
- [Delivery sequence](#delivery-sequence)
- [Deferred FluxMQ and Propeller option](#deferred-option-fluxmq-and-propeller-integration)

## At a glance

Loom is a reusable Erlang/OTP workflow engine. Embedded consumers use the same
**Loom Elixir SDK**, each with its own instance, product workflows, operations and
business rules, and can mount the optional **Loom Dashboard**. This was the initial
integration model for the five products. Atomic now targets the shared service
through APIs, as described below; the embedded option remains supported.

```mermaid
flowchart LR
    UI["Product UI: Phoenix / LiveView"] --> APP["Product code: workflows and rules"]
    APP --> SDK["Loom Elixir SDK"]
    DASH["Optional Loom Dashboard"] --> SDK
    SDK --> ENGINE["Embedded Loom engine"]
    ENGINE <-->|"Execution Protocol"| WORKERS["Product's existing workers"]
```

This arrangement runs inside each product. The applications share library code
and contracts, while retaining independent state, capacity and deployments.
The SDK is useful outside Phoenix; only the dashboard requires Phoenix.

## Agreed initial scope

The initial delivery selected embedded Loom: each product imports the library and
runs its own instance, coordinating its existing workers through native calls or their
existing APIs. Product code defines workflows, authorization and acceptance.
Loom owns coordination, waits, retries, cancellation, progress and recovery.

PostgreSQL is the durable workflow store for embedded hosts. ADR 0011 supersedes
the earlier shared Mnesia choice; products use the same engine storage contract.

Loom defines the shared architecture and public contracts. Lydian, like every
other product, adapts to them. Product briefs provide use cases and acceptance
scenarios; they do not mandate engine internals, storage technologies or legacy
API compatibility. A product-specific integration belongs in that product's
adapter. A new core capability requires a justified general requirement.

FluxMQ and Propeller remain deferred. A standalone server is now an accepted
product evolution under ADR 0009, with implementation pending on a separate service
track. The first embedded integrations must work without these services. Oban Pro
is the closest initial embedded Elixir comparison; Hatchet is a broader
workflow-platform comparison.

## Product evolution: shared Loom service

Applications may choose an embedded instance or, once implemented and qualified,
connect to a shared **Loom Server** deployment. The service hosts the same engine
and exposes authenticated Control API, Events and Query API, and Execution Protocol
interfaces. A shared dashboard provides scoped operational visibility across
applications. Products retain their workflows and business policy. Workers and
model credentials can be hosted by the platform or application under scoped
authority; products need not host a coordinator. Atomic specifically adopts this
service model with Airlock execution and removes its replaced orchestration after
legacy jobs drain. The [integration design](loom-airlock-atomic.md) supplies the
target deployment, execution and migration diagrams.

[ADR 0009](../../internal/decisions/0009-shared-loom-service.md) records the accepted direction,
required work and acceptance gates. Its first milestone is two independent
applications with separate workers and identities using one deployment, with scoped
access and demonstrated recovery after server/worker restart. Service APIs,
registration, remote execution, resource fairness, deployment and upgrade contracts
still need implementation. Existing instances and remote examples do not establish
production multi-tenant isolation, high availability or a completed server product.

Embedded deployment remains supported. This evolution preserves the current D6
checkpoint and D3–D5 qualified profiles; detailed service sequencing is separate.
PostgreSQL is the selected durable store under ADR 0011; deployment-scale
qualification remains separate from the completed migration.
Hosted SaaS, commercial terms and distributed failover are later decisions.

## Product direction and engineering principles

Loom is an independent infrastructure product for **agentic AI development**:
a reusable execution and coordination building block for systems that combine
agents, deterministic tools and human decisions. The primary market is agentic AI
infrastructure. Compete through controlled execution, recovery, developer experience
and operational clarity; the
[competitive research](agentic-infrastructure-competition.md) identifies the relevant
orchestration and agent platforms. The five owned products are its first consumers
and acceptance environments, not the limits of its design or authorities over it.

The implemented delivery is embedded Erlang/Elixir with PostgreSQL. Broader applicability
comes from coherent public contracts and independent execution adapters; it does
not require shipping every language SDK or deployment model at once.

### Agent authoring and operation

Design the common development cycle around coding agents using small source files,
versioned schemas, public tools and deterministic fixtures. Agents should compose
product operations, receive precise validation feedback, exercise a development run
and diagnose its evidence without learning the engine internals. CLI/MCP/SDK surfaces
must share the same semantics, scope and replay rules. A visual dashboard supports
review and oversight without becoming a required authoring interface.

Qualify this experience with clean consumer repositories and coding/non-coding
objectives; measure interventions, completion, repairs and context/tool cost. A large
API inventory and runtime correctness are necessary foundations but do not establish
this acceptance. New execution primitives ship their authoring examples, contracts
and diagnostic affordances in the same slice. See the [platform PRD](loom-platform-prd.md).

### Engineering principles

1. **Define execution semantics before transport.** Model logical steps, attempts,
   operations, deadlines, results, effects and uncertainty explicitly. A retry must
   say what can be repeated and who can authorize it. A successful transport call
   must not masquerade as a completed effect.
2. **Separate model decisions from authority.** Plans and tool calls are proposals
   until validated against allowed operations, current scope and pinned limits.
   Support bounded branching, fan-out/fan-in and repair through persisted decisions;
   model output cannot silently rewrite budgets, policies or approved objectives.
3. **Make recovery part of the state machine.** Record enough evidence to reconcile
   interrupted work and reject stale generations. Preserve uncertain effects until
   their outcomes are known. Qualify guarantees under named failure conditions;
   do not promise universal exactly-once execution of arbitrary tools.
4. **Use a small, consistent public surface.** Control API, Events and Query API and
   Execution Protocol are the boundaries for every consumer. SDKs and dashboards
   use them without private storage access. New products should not require forks
   or special cases in the engine.
5. **Keep product rules at the edge.** Domain validation, artifacts, authorization
   providers and acceptance policy belong in host integrations. Bring a capability
   into the engine only when it is a general orchestration requirement.
   **Evidence boundary clarified, 2026-09-22:** the deployer communicates with agents
   and normalizes events, measurements, model/source identities, evaluations and
   artifacts into Loom's public contracts. The dashboard validates and presents
   authorized evidence without provider-specific code. Loom Code adapters are one
   optional consumer, not a list of agents the dashboard must implement. Provider
   credentials, API/CLI formats, usage normalization and artifact storage belong to
   the deploying application. Additional agent integrations are outside D6's gate;
   see the [current D6 scope](dashboard-roadmap.md#d6--agent-operations-and-product-extensions).
6. **Bound work and make costs explicit.** Limit concurrency, waiting state, dynamic
   graph growth, output, repairs and spending. Preserve accounting through failure
   and distinguish missing usage from zero. Waiting must not consume worker slots.
7. **Make operations understandable.** Every waiting, failed or uncertain run needs
   an inspectable reason, supporting evidence and its permitted next actions.
   The dashboard must report engine truth, including incomplete cancellation.
8. **Prefer the simplest architecture that satisfies the contract.** Start with
   an embedded engine, PostgreSQL, a coherent SDK and an optional dashboard. Add services,
   adapters and abstractions for demonstrated requirements, not feature-count parity.

### How quality will be demonstrated

- Run state-machine invariant tests and fault injection for concurrent transitions,
  duplicate delivery, revoked authority, crash/restart, stale results and gate races.
- Test supported schema/definition upgrades and restoration from backups, with
  receipts preserved for the documented replay/recovery window.
- Exercise the same public contracts from coding and unrelated agent workflows.
  Test a clean SDK consumer and packaged dashboard, not only the monorepo checkout.
- Measure admission/dispatch latency, recovery time, memory per active/waiting run,
  bounded-history behavior and dashboard responsiveness on stated workloads.
  Record baselines and set release budgets from evidence rather than invented targets.
- Compare representative workflows against Hatchet and Oban, including integration
  code, recovery behavior, operator steps and deployment burden. Publish scoped,
  reproducible findings; architecture diagrams alone do not establish superiority.

Provider quality and market demand require their own evaluation. The engine's
correctness suite uses deterministic agents so model variability cannot hide a
workflow bug. Internal adoption supplies evidence of usefulness while external
users test whether the same contracts generalize.

## Public architecture and terminology

```mermaid
flowchart TD
    A["Elixir SDK · CLI · HTTP · MCP · Webhooks"] --> B["Control API"]
    B --> C["Loom engine"]
    C <-->|"Execution Protocol"| D["Agents · Compilers · Browsers · Services"]
    C --> E["Events and Query API"]
    E --> F["Dashboards · LiveView · Notifications"]
```

These boxes are interfaces and responsibilities, not separate required services.
Use these names consistently in code documentation, SDK guides and UI design:

| Boundary | Responsibility | Typical operations |
| --- | --- | --- |
| **Control API** | Change workflow state through authorized commands | Submit a graph, start a run, answer a question, decide a gate, cancel |
| **Events and Query API** | Read and observe workflow state | List runs, inspect status/history, retrieve events by cursor, subscribe to progress |
| **Execution Protocol** | Dispatch operations and receive execution evidence | Submit, inspect/reconcile, report progress/results, request cancellation |

The Elixir SDK exposes these contracts conveniently. A dashboard reads through
the Events and Query API and sends actions through the Control API. Worker results
enter through the Execution Protocol. HTTP and webhook adapters shown in the
target diagram are deferred; they are not necessary for embedded integration.

The engine depends on contracts. Clients and adapters depend on the engine's public
contracts; the engine must not import them. Storage, authorization, accounting and
artifact resolution are separate infrastructure interfaces, not worker plugins.

### Control API

Submit a versioned workflow definition, start a run, answer
questions, decide exact gates and request cancellation. Entry adapters authenticate
and normalize input into this API; they do not own workflow state or scheduling.
Natural-language/Markdown intake uses an optional planner that produces a graph
proposal for validation. Core workflows need not involve a model.

A UI, CLI or webhook receiver is usually just an API client, not code that needs
to be dynamically loaded into the engine. A restart-safe schedule requires a
durable trigger owner; an entry adapter's in-memory timer is insufficient.

### Execution Protocol

A worker can implement a model call, compiler invocation, browser action or bounded
agent operation. It receives typed input and returns results, progress and receipts
through the execution contract. Required semantics include stable operation IDs,
attempt generations, deadlines, authorization, cancellation and reconciliation.

Initially provide native Erlang behaviours and Elixir adapter behaviours, wrapping
each product's existing APIs where work already runs remotely. Asynchronous
submit/inspect/cancel handles are required even when the coordinator is embedded.
A new general remote worker transport is deferred. When introduced, specify a
matching language-neutral envelope plus claim/lease, heartbeat, completion and
cancellation delivery. Delivery may repeat; committed effects require duplicate-safe
receipts. A worker credential cannot establish arbitrary tenant scope.

Loom owns workflow transitions and logical retry policy. Executors can own bounded
internal agent loops and physical worker delivery, but the retry, cost and recovery
boundary must be explicit. If Loom must individually approve or recover an inner
step, expose that step to Loom instead of hiding it inside an opaque operation.

### Events and Query API

Provide scoped snapshots and durable cursor-based events independently of worker
dispatch. Generic dashboards, coding TUIs and host LiveViews can all consume them.
Artifacts remain references with host-controlled storage and authorization.

Observer delivery must not accidentally determine workflow success. An external
effect whose success is required, such as publishing an approved artifact, is an
execution step with receipts; it is not merely an event subscriber. Operator commands
from a dashboard go through the Control API, never direct storage writes.

## Ownership and integration across our products

| Owner | Responsibilities |
| --- | --- |
| Loom engine | Workflow state, dependencies, logical attempts, waits, bounded repair/retry, gates, cancellation, capacity/accounting coordination, events and recovery |
| Elixir SDK | Idiomatic APIs, supervision, workflow construction, adapter contracts, subscriptions and integration testing helpers |
| Dashboard | Scoped presentation, workflow inspection and authorized operator commands |
| Product | Approved objectives, domain workflows, current authorization, workers, validation meaning, acceptance, billing and artifacts |

One host project may contain many Loom workflows. Keep host project, host run,
workflow, task, attempt and operation identities distinct. Neither the SDK nor
the dashboard owns another workflow scheduler or database.

| Product | Example initial workflow | Existing capabilities retained in the product |
| --- | --- | --- |
| Clara | Context → draft → review → bounded revision → approved draft | Providers, prompts, brand rules and content storage; publishing is a separate authorized effect |
| Lydian | Confirmed requirements → draft test → execution/review → host acceptance | Browser broker, requirements, isolation, customer evidence and release rules |
| Synth | Pinned board → validation → candidate/repair → approval → conditional revision acceptance | Rust compiler, model workers, revisions and evidence |
| Atomic | API-submitted generation → Airlock execution → verification → candidate decision; separate publication workflow | Generation/verification logic, versions, artifacts, billing policy and authorized domain mutations; Loom owns orchestration |
| Parallax | Authorized input → validation → inference → plan/result | Inference services, uncertainty rules and product decisions; no added customer-cluster write path |

These are migration targets, not claims that the integrations already exist.
All products may change to support the shared architecture. Move generic lifecycle
and logical retry code into Loom, preserving one owner for each active run.
Worker placement and physical execution leases can remain in existing executors.
Synth's existing Temporal runs retain their owner until drained. For Atomic, new
selected requests go to Loom APIs while existing Atomic-owned work drains. Then
remove its replaced dispatcher, attempt reconciliation and execution lifecycle
code. Atomic keeps transactional app-mutation fences and publication checks as
domain safeguards, not a second orchestrator. A temporary bridge is migration
scaffolding with a removal gate, not the target architecture; see
[ADR 0012](../../internal/decisions/0012-atomic-as-loom-service-client.md).

## Loom Elixir SDK

`loom_elixir` is the official in-process SDK, available to all five products.
Atomic's selected remote-service integration requires a network client with the
same public semantics; that client is not implemented by the current in-process
facade. The SDK wraps Erlang functions in idiomatic Elixir and includes more than
this thin wrapper:

| SDK component | Host benefit |
| --- | --- |
| Client API | Use the Control API and Events and Query API with versioned public values |
| Supervision helpers | Start and configure a named instance under the host supervisor |
| Workflow builders | Express operations, dependencies, branches, questions, gates and limits |
| Adapter behaviours | Implement execution, authorization and related host hooks |
| Event subscriptions | Feed custom product screens and the optional dashboard |
| Testing helpers | Use deterministic workers and adapter conformance fixtures |

Initial SDK calls stay inside the host's BEAM VM; there is no required HTTP server
or network serialization between the SDK and engine. Public values are Elixir-friendly
maps; internal Erlang records stay private. Builders offer convenient construction,
but the engine must still validate all commands and graphs. Scheduling, persistence
and authoritative workflow validation do not move into the SDK.

The initial SDK is implemented in `packages/loom_elixir`; see its
[guide](../../../packages/loom_elixir/README.md) for exact signatures and tested
consumer installation. Builders currently cover fixed operation/gate DAGs; branches
and questions await engine support. No Hex release has been published.

## Storage and correctness baseline

Use PostgreSQL as the authoritative workflow store with isolated state per
instance. The store boundary encapsulates transactions and testing; explicit ETS
remains ephemeral and does not qualify durable execution. There is no second
durable runtime backend. Product data remains host-owned.

[ADR 0011](../../internal/decisions/0011-postgresql-single-durable-store.md) supersedes
[ADR 0007](../decisions/0007-mnesia-storage-and-growth-boundaries.md). A host can
commit its SQL mutation and receipt through the explicit `Loom.Effects` transaction.
That does not make arbitrary workflow commands, remote services or filesystem
mutations one atomic transaction. External effects require verified receipts,
reconciliation and, when appropriate, a durable outbox/receiver boundary.
Large-history and failover qualification remain separately scoped follow-up work.

Before a durable embedded release, require:

- Atomic conditional state transitions with ordered events, pending effect intents
  and idempotency outcomes committed together.
- Trusted instance/tenant/resource scope on commands, reads and dispatch, with fresh
  authorization before protected effects and no bearer credentials in workflow state.
- Stable operation identities, execution fencing and durable host effect receipts
  so lost responses can be reconciled before attempting another effect.
- Approvals bound to exact gate occurrences, candidate/input digests and evidence.
- Persisted definition, adapter and policy versions, deadlines and cumulative limits;
  compatible resumption, explicit migration or suspension on upgrade.
- Distinct cancellation request, fencing, stopped execution and cleanup states.
- Reservations and replay-safe settlement, preserving uncertain usage, bounded
  history/payloads and enough receipt retention for the supported recovery window.

Storage persistence alone does not qualify these guarantees. Start with a documented
single-node durability envelope, and test process/VM restart, worker loss and
cross-store uncertain effects. Detailed requirements and the full failure matrix
live in [the embedded integration plan](embedded-loom.md).

The observability direction preserves [existing API metrics](api-telemetry.md) and
Prometheus export while adding optional OpenTelemetry tracing under
[ADR 0008](../../internal/decisions/0008-optional-opentelemetry-tracing.md). Hosts will own
sampling, exporters and backend access; trace correlation must not become workflow
authority. This tracing integration remains unimplemented and will be qualified
separately before broader remote-executor deployment support.

## Adapters, plugins and workflow packs

- An **adapter** implements a specific contract: storage, execution or event delivery.
- A **workflow pack** provides versioned workflow definitions, operation schemas and
  domain policies using public extension points.
- A **plugin** is the distributable package for one or more adapters or workflow packs.

Start with ordinary packages and explicit registration. A small manifest can declare
plugin ID/version, compatible protocol versions, operation names, schema versions,
required capabilities and effect/recovery semantics. Pin the resolved versions on
each workflow; an unavailable compatible implementation suspends execution.
The host grants capabilities; declaring them in a manifest does not grant authority.

Avoid a marketplace, runtime code downloading and hot plugin replacement in the
initial implementation. In-process extensions are trusted application code. Remote
workers supply a process boundary, with authentication and explicit operation
permissions; transport alone is not an execution sandbox.

## Coding can be a separate repository

The planned [Airlock integration](../../internal/decisions/0010-airlock-agent-execution.md)
places agent deployment, sandbox sessions and evidence collection behind a host
adapter. The adapter maps Loom attempt identity/authority to Airlock and normalizes
execution information for the shared evidence APIs. Airlock's configured runner
supplies the execution environment; Loom remains the workflow authority. This is
separate from completing D6 and requires no agent-specific dashboard code.

The target dependency direction is:

```text
loom-coding -> Loom public SDK/protocol -> loom engine
product adapters -> Loom public SDK/protocol -> loom engine
```

`loom-coding` owns objective intake, coding workflow definitions, Git operations,
coding CLI adapters, prompts, code-review policies and its specialized CLI/TUI.
It can bundle Loom into a standalone release or connect to a Loom server. The
engine must build and run without Git, native shell helpers or coding dependencies.

Keep engine, protocol specifications, conformance tests and first SDKs together
initially. Move coding into an independently built package and then its own
repository once the public boundary passes tests. Product adapters live alongside
their product. Give plugins independent versions with declared engine/protocol
compatibility rather than requiring every repository to upgrade in lockstep.

Prove this separation in CI: build the engine alone; build coding against a pinned
published artifact or clean checkout; forbid private headers and internal module
imports; run coding and non-coding workflows against the same public API.

## Deployment: embedded first, server deferred

1. **Embedded:** Erlang/Elixir hosts supervise instances and call the native API.
2. **Server distribution:** a thin executable distribution adds authentication,
   the remote API and operational configuration around the same engine, allowing
   hosts and workers in other languages.

Deliver embedded execution first using existing product workers, including workers
already behind product APIs. A future general remote protocol and server
distribution can follow without replacing workflow semantics or adding a second
scheduler. Public hosting requires its own deployment/security qualification; it
is not established by supporting two instances in one BEAM VM.

Keep the initial workflow model explicit and serializable: operations, dependencies,
branches, waits, gates and bounded expansion. Persist graph changes and decisions.
Do not simultaneously attempt transparent replay of arbitrary code in every SDK.

## Competitive context

The [competitive research and product direction](agentic-infrastructure-competition.md),
updated 2026-09-25, is the canonical comparison. It covers orchestration platforms,
agent deployment, sandboxes, gateways and observability, with sources and explicit
limits on what has been verified.

**Primary product priority: agentic AI infrastructure.** Loom plus Airlock should
serve applications whose agents execute tools, produce artifacts and mutate
business systems. Trigger.dev and Inngest are the primary product experience
comparisons; Hatchet is the closest service architecture reference. LangSmith
Deployment and AgentCore are direct platform comparisons. Oban
Pro/Web and DBOS remain embedded alternatives. Temporal and Restate are durability
references. See the report for the evidence behind these assessments.

The recommended differentiation is the integrated experience of controlled
execution, approvals tied to exact evidence, bounded spending and recoverable
business actions. These are hypotheses to demonstrate through Atomic and external
users, not claims that competitors cannot implement them. Generic orchestration
features, PostgreSQL, self-hosting and a dashboard do not establish an advantage.
The report's delivery recommendations extend the accepted direction; they do not
mark the shared service implemented or change current qualification limits.

## Dashboard direction

For the agent infrastructure product, use the
[dashboard organization proposal](agentic-dashboard-organization.md) as the current
design reference. Trigger.dev and Inngest inform run discovery, live investigation
and application context. The proposal preserves the existing visual language and
graph while adding an explicit staged plan for the service-era dashboard. Its new
pages and APIs remain proposed; the [user guide](../../dashboard.md) describes
implemented behavior.


The user identified Hatchet's dashboard as a preferred reference. Include a
first-party optional `loom_dashboard` Phoenix/LiveView package in the product
direction. Each host can mount it under its own authentication and authorization,
alongside its product UI, while the engine remains independent of Phoenix.

The user also selected [Oban Web](https://oban.pro/web) as a reference. Its embedded
installation model closely matches the agreed Loom scope. Use its live filtered
job lists, queue/capacity views, contextual actions and workflow drill-down as
functional references alongside Hatchet. Oban Web also documents workflow graphs
and retries, so do not imply those capabilities distinguish Loom by themselves.
Keep the initial navigation centered on Runs, Needs attention, Workers and Usage;
add schedules when the engine supports them. Approval screens must identify exact
candidates and evidence, and distinguish retryable failure from uncertain effects.

### Repository and technology

Keep the dashboard in this repository as an independently buildable Mix package
at `packages/loom_dashboard`, alongside `packages/loom_elixir` and a small
`examples/dashboard_host` Phoenix consumer. These are proposed paths; they are not
present yet. Keep the existing root Rebar3 build for Erlang. The Mix projects have
their own build/test entry points; do not place an Elixir application in the
Rebar3 `apps/` tree and expect the existing build to compile it.

```text
loom/
├── apps/                      # Existing Erlang applications; engine extraction continues here
├── packages/
│   ├── loom_elixir/           # Official Elixir SDK (planned)
│   └── loom_dashboard/        # Optional UI package (planned)
└── examples/
    └── dashboard_host/        # Phoenix development/test consumer (planned)
```

The reusable engine must ultimately build independently of the coding runtime.
The current root Rebar3 build still includes coding components and its native
helper; this target layout does not make the current root a ready-to-use library.

The dependency direction is `loom_dashboard -> loom_elixir -> engine`. The engine
does not depend on the dashboard or Phoenix. Keep them in one repository while
the public contracts are evolving, but test the dashboard as a public-API consumer
and distribute it as its own package. Repository separation is optional later.

Use Elixir, Phoenix LiveView and HEEx components. Build the visual system with
Tailwind CSS and CSS design tokens, shipping compiled, scoped styles with the
package so hosts need not reproduce its Tailwind pipeline or inherit a global
CSS reset. Use SVG and small LiveView JavaScript hooks for graph interactions;
introduce a layout library only when the actual graph layouts require one.
Keep any JavaScript lifecycle scoped to the graph and compatible with LiveView
DOM updates. Consumers should receive versioned assets through a documented
mount/static-assets integration without building them at runtime.

Mount the dashboard in the host's existing Phoenix endpoint/router and reuse
its LiveView connection and authentication hooks. A host integration module
resolves the Loom instance and trusted actor/resource scope. Every read and action
still enforces current authority in the API; UI visibility is not authorization.
Use native event subscriptions or a host PubSub bridge for update notifications,
then catch up from durable snapshots/events after reconnecting. Workflow execution
must survive the LiveView process exiting. The dashboard owns no workflow database.

Start with Runs and Run detail against a deterministic fixture. Validate with
LiveView tests and a small browser test covering graph interaction and reconnection.
Build a host release to verify assets and package dependencies. Then add approvals
with host-specific evidence rendering, followed by worker capacity and usage views.

Initial screens: a filterable run list; run detail with graph, attempt timeline
and bounded logs/results; an approval/question inbox; and worker capacity and
usage views. Make the blocked step, reason and next permitted action visible.
For approvals, show the exact candidate and evidence through host-provided views.
Product-specific artifact rendering belongs in host extensions.

The dashboard reads the Events and Query API and sends actions through
the Control API. It must not read storage directly or run a second coordinator.
Retry and cancellation actions reflect engine policy and truthful execution state.
Do not require cross-product aggregation, a new central server or FluxMQ to ship
the initial dashboard. Build the run list and run detail against the first embedded
fixture, then add the approval inbox.

Hatchet documents run inputs/outputs, retries, traces and logs in its
[observability UI](https://hatchet.run/platform/observability). This is a functional
reference rather than a completed visual design for Loom. Its
[2026-08-25 announcement](https://hatchet.run/announcement/workflow-pause-and-viewer-roles)
also reports embedded support for Python and TypeScript; therefore embedding alone
must not be presented as a distinguishing capability over Hatchet.

## Deferred option: FluxMQ and Propeller integration

This section preserves the explored integration direction. It is outside the
agreed initial implementation; neither product is a dependency of embedded Loom,
the Elixir SDK or the dashboard.

Inspection of the local FluxMQ and Propeller repositories on 2026-09-16 supports
using them as optional, separately distributed integrations. They provide useful
transport and execution machinery, while requiring explicit ownership boundaries.

| Component | Responsibility in the proposed combined deployment |
| --- | --- |
| Loom | Workflow dependencies, waits, approval, logical attempts, budgets and recovery decisions |
| FluxMQ | Message routing, durable delivery, consumer flow control and event distribution |
| Propeller Manager | Proplet discovery, execution placement, capacity and bounded execution handles |
| Propeller Proplet | Run compatible Wasm workloads, report results and enforce runtime capabilities |
| Host product | Current authorization, business acceptance, product effects and artifact ownership |

### FluxMQ transport adapter

Provide a `loom_transport_fluxmq` integration for remote execution commands,
results and cancellation, and a separate event publisher for UI/integration
consumers. Native calls inside a Phoenix application need not traverse the broker.
Use competing consumers for execution delivery and distinct consumer groups for
independent observers; accidental fan-out must not assign a mutating operation
to multiple executors. Propeller-targeted work goes through the manager's placement
decision, rather than an independent competing assignment directly to proplets.

Publish from Loom's committed outbox with stable operation/event identifiers.
A broker acknowledgement means transport acceptance under the configured durability
policy, not that an external effect completed. MQTT QoS 2 does not establish
exactly-once business mutations. Workers need durable inbox/deduplication and
result receipts/outboxes; Loom persists a validated completion before acknowledging
its delivery. Long-running workers may acknowledge after durable acceptance into
their inbox, with execution reconciliation handled separately.

Explicitly provision the queue type, durability, retention, scope and access policy.
Do not rely on automatic ephemeral queues or ordinary topic capture for required
dispatch/results. FluxMQ's [queue documentation](https://www.absmach.eu/docs/fluxmq/messaging/durable-queues/)
states that ordinary topic capture can occur after the publisher is acknowledged.
Its local `queue/manager.go` also distinguishes buffered and fsync acknowledgement
and explicitly rejects some replicated/fsync and atomic-batch combinations. Choose
and test a supported deployment profile; do not infer the failure envelope from
the broker's README feature list. Retain the Loom outbox until the required durable
handoff is established. Broker failure does not justify a new logical attempt.

Loom retains authoritative workflow state and ordered event identity. FluxMQ
carries copies to consumers; broker retention must not erase workflow recovery
state or effect receipts. Transport offsets do not replace scoped Loom event cursors.

### Propeller executor adapter and workflow ownership

Propeller already has the fleet machinery: MQTT-connected Rust proplets, Wasm
runtimes and OCI artifact distribution. See its [architecture](https://www.absmach.eu/docs/propeller/architecture/)
and [Proplet documentation](https://www.absmach.eu/docs/propeller/proplet/).
Expose that through `loom_executor_propeller` with submit, inspect/reconcile and
cancel operations and a durable mapping from Loom operation identity to Propeller
execution identity. Pin artifact digests and required runtime capabilities.

Propeller also has a real workflow coordinator: `manager/workflow.go` starts tasks
when dependencies become ready. Its placement interface,
`pkg/scheduler/scheduler.go:SelectProplet`, has a different responsibility. Target
Loom for generic workflow coordination while retaining placement in Propeller.
Propeller can become another Loom consumer for its job/workflow API, using the
remote control interface from its Go manager. Migrate active runs by explicit
owner; never run both dependency coordinators for the same workflow. Federated
learning and device-specific policies remain Propeller workflow definitions.

This adapter is not qualified by today's `StartTask`/`StopTask` API alone. In the
inspected `manager/service.go`, starting work persists and publishes in separate
steps, and stopping publishes a command and removes assignment/accounting state
without that call demonstrating worker cleanup. Add stable operation deduplication,
durable dispatch/results, execution generations, reconciliation and separately
acknowledged cancellation/cleanup before claiming Loom's stronger contract.

The documented host runtime delegates to an external Wasm runtime. It is not
evidence that arbitrary coding CLIs, browsers, native compilers or Firecracker
guests already run under Propeller. Use it for compatible Wasm operations first;
retain native/container/microVM executors for other workloads. Shared Wasm plugin
packaging may reuse Propeller's plugin experience, but its manager/proplet hooks
and Loom's adapter lifecycle require different interfaces.

### Future joint acceptance fixture

Submit a small workflow to Loom with one deterministic Wasm step dispatched through
the Propeller adapter, using FluxMQ between manager and proplet. Preserve an operation
receipt, deliberately lose result delivery, restart Loom and reconcile the original
result. Repeat with duplicate dispatch, broker disconnection, stale completion and
cancellation during disconnection. Confirm one logical result, preserved budgets
and honest cancellation status. Extend to physical duplicate-execution prevention
and product-effect receipts where the executor claims those guarantees.

Keep three independently useful distributions: embedded Loom; Loom with remote
transport; and Loom with FluxMQ plus Propeller fleet execution. A user can choose
the complete stack without every Loom user needing all its services.

## Delivery sequence

The [embedded implementation backlog](embedded-implementation-plan.md) expands
these milestones into sequenced implementation slices, source boundaries and
acceptance tests. It is the execution checklist for the embedded track. The
[Loom, Airlock and Atomic design](loom-airlock-atomic.md#bounded-delivery-and-validation)
defines separate service integration slices and Atomic scheduler removal.

The backlog records delivered contract, instance and structured workflow foundations.
The broader milestones below remain unqualified until SDK and durability work passes. Existing
standalone implementation history is recorded separately in the
[standalone delivery plan](implementation-plan.md).

| Milestone | Deliverable | Acceptance |
| --- | --- | --- |
| 1. Public boundary | Instance-scoped engine, Control API, Events and Query API and Execution Protocol | Coding and deterministic non-coding workflows use public interfaces; two instances remain isolated |
| 2. Elixir integration and first UI | `loom_elixir`, development host, dashboard Runs and Run detail | Host supervision and release packaging work; live updates/reconnection work; no coding prerequisites for the engine consumer |
| 3. Durable contracts | Atomic PostgreSQL storage, authorization, receipts, asynchronous recovery, bound gates and limits | PostgreSQL and execution recovery tests pass; no duplicate accepted effects or renewed budgets |
| 4. Lydian and Synth | Host adapters, approval inbox and concrete acceptance workflows | Lydian authoring survives restart/cancellation; Synth recovers a lost acceptance response for the exact approved revision |
| 5. Repeatable adoption | Clara, Atomic and Parallax integrations; worker/usage dashboard views | Product-specific acceptance and single execution ownership; replaced loops retired after drain |

Specify durable identities and schema boundaries during milestone 1. Milestone 2
uses controlled fixtures; customer effects must wait for milestone 3 qualification.
Coding extraction and regression tests continue through every milestone. A separate
coding repository can follow once it consumes only a pinned public engine API.

## Product validation and later work

1. Test the same acceptance scenario against the most relevant alternatives,
   beginning with Oban Pro and DBOS/Temporal as applicable. Compare integration
   code, recovery behavior, operation control and deployment burden. If a mature
   engine meets the requirements with less work, explicitly revisit building the
   execution substrate versus offering Loom's policies and integrations above it.
2. Validate demand outside the five owned products. A possible commercial offering
   is hosted orchestration and an operations console with customer-hosted workers,
   plus supported private deployments. Pricing and licensing remain separate decisions.
3. Develop the separate service track accepted in
   [ADR 0009](../../internal/decisions/0009-shared-loom-service.md), starting with explicit network
   contracts and a two-application qualification plan. Select client languages and
   transports from integration needs. FluxMQ, Propeller, a plugin marketplace,
   dynamic code loading and multi-node failover remain outside initial scope.

The immediate architectural deliverable is an engine that both coding and a
non-coding product consume through the same public contracts, with independently
replaceable entry clients, workers and observers.

The explicitly authorized D6 follow-up adds [retained host attempt reports](attempt-reports.md)
for durable identities and auditable late/corrected counters, plus settled
[artifact lifecycle responsibilities](artifact-availability.md). It does not add
agent-specific dashboard integrations or change the future Airlock boundary.
