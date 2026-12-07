# Current architecture

Loom is a generic Erlang/OTP workflow engine used through an embedded Elixir SDK
or an authenticated shared HTTP service. The dashboard, authoring tools, independent
client/worker runtime, optional Airlock adapter and Loom Code build on those interfaces. PostgreSQL
is the only durable backend; explicit ETS instances support disposable tests.
The PostgreSQL transition is complete for the
[recorded development scope](../archive/pg6-release-qualification.md).

```mermaid
flowchart TD
    Client[Independent application / CLI / MCP] --> Server[Loom Server: HTTP and scoped credentials]
    Server --> SDK
    Remote[Independent worker / optional Airlock] --> Server
    User[User or host integration] --> Host[Authenticated host application]
    Host --> SDK[Loom Elixir SDK]
    Dashboard[Loom Dashboard in host Phoenix endpoint] --> SDK
    SDK --> API[Erlang Control and Query APIs]
    API --> Owners[Instance services and workflow owners]
    Owners --> Store[Store facade and PostgreSQL transactions]
    Store --> PG[(PostgreSQL)]
    Owners --> Workers[Supervised operation workers]
    Workers --> Operations[Host operations or Loom Code]
    Operations --> External[Business systems, agents and Git]
```

Both paths use the same native execution and storage contracts. `loom_server` owns
HTTP authentication and protocol handling; trusted host policy still authorizes
native operations. The generic engine owns no HTTP endpoint or provider account.
The CLI/MCP adapter uses published service/authoring interfaces, and remote workers
retain their own journals and effect evidence. Application migrations are separate
from availability of the shared service.

## OTP applications and package ownership

| Layer | Owns | Must not own |
| --- | --- | --- |
| `loom_core` | Protocol validation, authorization boundaries, graph execution, scheduling, command/query behavior, gates, capacity and retained evidence. | Repository policy, model/provider choices, UI or coding-specific state. |
| `loom_store` | Store records, transactions, codecs, SQL schema, pools, ownership and explicit ETS. | Product workflows or user authentication. |
| `loom_trace` | Optional OpenTelemetry context and spans. | A separate execution or accounting authority. |
| `loom_server` | Authenticated HTTP APIs, worker protocol, packaged host and optional HA wrapper. | Product-specific planning or a second scheduler. |
| `loom_client` | Independent application/worker clients and worker journals. | Native engine/store access. |
| `loom_authoring` | Development commands, diagnostics and deterministic fixtures. | Runtime upload of arbitrary executable source. |
| `loom_airlock` | Airlock execution and gateway integration. | Workflow ownership or invented cleanup/accounting evidence. |
| `loom_elixir` | Public Elixir facades, builders, behaviours, subscriptions and helper interfaces. | A second workflow state machine. |
| `loom_dashboard` | Scoped LiveViews/components, host callback interfaces and packaged assets. | A scheduler, database, independent authentication or a second LiveView client. |
| `loom_code` | Finite coding graph, trusted repository configuration, agent/process/Git operations, candidate evidence and local publication. | Private workflow persistence, bypassing the SDK, or automatic main-branch merge. |
| Host application | Authentication, authority, instance/pool lifecycle, operations, business data, transport, artifacts and deployment. | Treating user input as trusted module/command configuration. |

The root `rebar.config` builds `apps/*` with `epgsql`, `pooler` and `opentelemetry_api`, including the optional
`loom_trace` application. Each native
application also has a Mix project so SDK consumers build the same sources through
normal dependencies. Loom Code alone builds the Linux C process guard.

## Read the source in this order

1. [Loom facade](../../packages/loom_elixir/lib/loom.ex) and
   [workflow builders](../../packages/loom_elixir/lib/loom/workflow.ex): public calls.
2. [Control](../../apps/loom_core/src/loom_control.erl) and
   [Query](../../apps/loom_core/src/loom_query.erl): command/read entry points.
3. [Instance](../../apps/loom_core/src/loom_instance.erl) and
   [coordinator](../../apps/loom_core/src/loom_project_coordinator.erl): ownership and transitions.
4. [Store facade](../../apps/loom_store/src/loom_store.erl) and
   [PostgreSQL store](../../apps/loom_store/src/loom_store_pg.erl): atomic durable state.
5. [Operation behaviour](../../packages/loom_elixir/lib/loom/operation.ex) and
   [authorization behaviour](../../packages/loom_elixir/lib/loom/authorization.ex): host boundaries.
6. [Embedded supervisor](../../examples/embedded_host/lib/embedded_host/application.ex)
   and [storage owner](../../examples/embedded_host/lib/embedded_host/storage.ex): executable wiring.

Some internal modules retain historical `project` and `task` names. Their generic
records do not reintroduce the removed standalone coding-project engine.

## Command and execution path

A trusted host builds context and a versioned command. The native API validates
shape/limits and evaluates current host authorization. The state owner checks
identity, expected revision, replay receipts and eligibility, then commits the
transition, associated events and command receipt atomically.

A workflow retains an immutable versioned definition with registered operations,
dependencies and bounded loop, signal and child-workflow constructs. Local workers
or authenticated remote workers execute admitted attempts; the coordinator owns
their durable lifecycle. See [execution primitives](../execution-primitives.md).
Admission observes local capacity, outstanding reservations, budgets and policy.
Before an effectful invocation, the engine persists the exact dispatch intention.
Worker results are correlated to instance/scope/workflow/task/attempt/operation,
generation and input digest. Completion authority and evidence are checked again.

Host authorization is synchronous and must return promptly. It must not reenter the
same state owner while that owner is evaluating a command. Arbitrary host callbacks
and external side effects do not belong inside retryable SQL transactions.

## Execution accounting and Airlock

Loom accounts for execution because reservations and usage must remain bound to
an attempt through concurrency, cancellation and recovery. Airlock supplies runtime
controls and provider evidence; its independent adapter connects those to Loom's
worker and stable-call contracts. Applications choose accounting units and retain
customer credit, FX, markup, BYOK and payment policies.

The gateway reserves before forwarding and durably retries capture. An optional
product acknowledgement keeps the outbox until the application saves the confirmed
settlement. Recovery never repeats inference. Unknown consumption retains liability;
observed sandbox cleanup separately governs release of runtime capacity.

See [execution accounting and Airlock](execution-accounting.md) for the ownership
matrix, sequence diagram, callback contracts, failure behavior, application policy
boundaries and source/test map. [Runtime admission](../runtime-admission.md) owns deployment wiring.

## Database and instance ownership

Each active run has its own supervised process tree. One that keeps crashing ends
without touching other runs, and the instance's recovery owner starts a process for any
active run that has none, at most every five seconds and less often for a run that fails
again (`loom_run_keeper`).

Core schema 21 includes durable workflow/attempt records, step journals, run output streams, durable memory, retained collections,
command receipts, effects, accounting, schedules and query projections. Typed SQL
columns/indexes support bounded queries; canonical payloads preserve authoritative
records. The codec uses a versioned tagged representation with existing-atom,
size/depth/node limits, not arbitrary executable Erlang terms or a cross-language API.

Administrative migrations use checksums, locking and structural checks. Runtime
roles receive explicit privileges and cannot migrate. Pool startup validates the
existing schema and writable PostgreSQL profile. Runtime code never creates an
implicit replacement database or selects another backend after failure.

Each durable instance has one active owner, with database ownership fencing and
epoch-bound handles. PostgreSQL instances are temporary supervisor children.
Ownership loss stops local work instead of automatically reacquiring and replaying.
The fail-stop host requires an explicit restart. The opt-in `Loom.Server.HA` wrapper
can acquire ownership through the same PostgreSQL fences and recover the original
instance. Only one candidate owns it at a time; failover never authorizes replay of
unknown effects. See [HA operations](../high-availability.md) for the tested topology.

Separate IDs isolate instances. Context scopes and per-workflow authorization
further restrict reads and commands inside an instance. Shared capacity/telemetry
are instance-wide administrative observations and require separate permissions.

## Queries, events and evidence

Queries validate context and apply current host authorization. Collections use
bounded projections and fail explicitly on overflow instead of returning partial
totals. Workflow detail and reconciliation retain authoritative evidence. Private
query projections must preserve parity with those records.

Ordered workflow events are distinct from revisions and rolling activity. SDK
subscriptions deliver bounded pages with acknowledgements and reauthorize polls.
Event-window expiry requires refreshing a snapshot/cursor, not manufacturing missing
history. Command receipts and accounting evidence have separate retention needs.

Activity is host-redacted, bounded observation. Versioned attempt reports retain
host observations beyond the rolling window. Reported usage is not verified billing.
Artifacts and download authorization belong to the host; database restore cannot
recover external bytes on its own.

## External effects and recovery

Database commits do not make arbitrary network/filesystem work exactly once.
An uncertain result, interrupted worker or restart can leave a workflow suspended.
Inspection, external cancellation, verified retry and continuation are explicit
commands. Neither a declared idempotent effect nor a receipt-shaped string is proof
that replay is safe.

`Loom.Effects` allows a host SQL mutation and its completion receipt to commit in
one PostgreSQL transaction. `Loom.Outbox` retains bounded delivery/fence intent and
claims; the host owns polling, transport, current authority and receiver evidence.
The [remote example](../../examples/remote_host/README.md) demonstrates that contract
with an authenticated loopback receiver and durable receiver identity.

Retained coding work additionally depends on Git worktrees/objects and stable
receipt keys. Loom Code publishes a local candidate branch only after its gate;
remote push and merge remain host integrations.

## Current limits and historical material

OpenTelemetry, the shared service and coordinator HA are implemented. Qualification
is bounded: separate-host redundancy, PostgreSQL promotion, large retained-history
tiers, longer soaks and live provider acceptance need their own evidence. See
[current status](roadmap.md), [release evidence](qualification/v0.1.0/README.md) and
[operations](../operations.md).

Mnesia runtime modules, release dependencies and `Loom.Import` are removed. Only
pinned offline exporter/source-fixture tooling still uses the old runtime in an
isolated checkout. Historical Mnesia and standalone architecture descriptions in
ADRs/plans explain past decisions; they are not current deployment instructions.
