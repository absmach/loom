# Embedded Loom integration plan

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

**Status:** Architecture accepted in [ADR 0004](../../internal/decisions/0004-embedded-engine-and-public-interfaces.md);
implementation started with [native v1 contracts](embedded-contracts-v1.md) and
supervised instance isolation and read-only structured workflow facades. Durable
effects, dashboard packages and product qualification remain pending. The
[Elixir SDK](../../../packages/loom_elixir/README.md) now has qualified consumer builds.
**Date:** 2026-09-16
**Inputs:** [User-supplied Lydian and Synth integration briefs](integration-briefs/README.md),
checked against Loom and selected host source files.

The [canonical product architecture](loom-product.md) owns the current scope,
SDK/dashboard packaging and delivery overview. This plan supplies the detailed
correctness requirements and product acceptance fixtures. A general remote server,
FluxMQ and Propeller are deferred; existing remote product APIs remain usable
behind embedded execution adapters.

Loom's accepted architecture governs every integration. Product briefs supply
use cases and acceptance evidence, not mandatory engine implementation choices.
Lydian and the other products must adapt to Loom's contracts; product-specific
requirements remain in host adapters unless they justify a general engine capability.

## Recommendation

Keep Loom in Erlang. Extract a supported, independently consumable OTP engine,
retain standalone coding as a profile built on that engine, and keep product
adapters in the products that own them. Each Phoenix application supervises its
own Loom instance. One instance coordinates many workflows; a product project
can own many workflows. No shared cross-product orchestration service is needed
for the first release.

All five products are under common ownership and can change to support the best
shared architecture. Their current internal APIs are migration inputs, not fixed
constraints. The target is one implementation of workflow lifecycle, scheduling,
retry, waits and recovery in Loom. Product executors implement bounded operations;
they must not retain competing workflow loops after migration. Share the engine
code and contracts while deploying instances independently with each product.

Use Lydian to prove the first non-coding workflow, then Synth to prove immutable
approval and effects across two stores. Adopt the engine incrementally in Clara,
Atomic and Parallax after those contracts hold. These latter workflow choices need
product-level qualification; they are not completed audits.

ADR 0004 supersedes ADR 0003's standalone-only scope while preserving its local
coding product. This does not restore the withdrawn external-service migration;
embedded execution is the agreed initial scope.

## What exists and what needs extraction

| Source | Current behavior | Required change |
| --- | --- | --- |
| `apps/loom/src/loom_api.erl` | Map projections, Markdown submission, calls to global services | Versioned structured commands, explicit instance and trusted context, graph submission |
| `apps/loom/src/loom_sup.erl` | Named global context, capacity, planner and project services | Per-instance dependencies and host-controlled startup |
| `apps/loom_core/src/loom_project_sup.erl` | Always starts repository and merge services; acceptance configuration requires repository/merge | Workflow supervision with optional coding services and host acceptance |
| `apps/loom_store/src/loom_store_backend.erl` | Independent record and event operations | Conditional atomic transition, ordered events, intents and idempotency |
| `apps/loom_store/src/loom_store_mnesia.erl` | Opt-in disk-backed tables, individual dirty writes | Strong transaction contract, isolation and documented acknowledgement semantics |
| `apps/loom_adapters/src/loom_worker_adapter.erl` | Synchronous `run/2` | Additional asynchronous execution protocol |
| `apps/loom_core/src/loom_project_sup_sup.erl` | Scoped reconstruction through explicit supervisor/store references | Pinned versions and effect reconciliation |
| Root `rebar.config` | Standalone release and native runtime build hook | Library packaging that does not build or start the coding runtime |

The existing umbrella is useful organization, but its application boundaries are
not yet a supported embedding boundary. Persistence and coding restart recovery
already exist; generic durable effects and tenant-safe embedding do not follow
automatically from them.

## Ownership

| Shared engine | Optional coding profile | Host product |
| --- | --- | --- |
| Graph validation and scheduling | Markdown intake and coding planner | Approved objective and domain workflow definitions |
| Workflow/task/attempt state | Git repositories, branches and worktrees | Tenant, resource and actor authorization |
| Waits, questions and bound gates | Coding CLI integrations | Models, prompts and typed operation implementations |
| Bounded retries and repair coordination | Code validation, review and merge | Meaning of validation and acceptance |
| Execution intents and reconciliation | Local command runtime | Broker, sandbox, compiler or inference infrastructure |
| Event cursors, limits and accounting hooks | Standalone CLI/TUI and trusted-local policy | Product records, billing, artifacts and UI |

The engine schedules a repair allowed by a pinned policy. The host determines
whether that repair preserves the objective and satisfies the domain criteria.
An agent assessment is evidence, never authority to accept a product change.

### Packaging and import

Target one small public engine package, provisionally `loom_engine`, with the
protocol behaviours, instance supervisor and generic orchestration. Keep storage
implementation boundaries explicit; Mnesia is the chosen durable workflow store
and ships alongside the engine. No additional durable backend is planned. Keep all Loom-owned
packages in this repository initially and version them together. Extract existing
modules incrementally rather than reimplementing their state machines.

The shared `loom_elixir` SDK provides an idiomatic facade, supervision helpers,
workflow builders, adapter behaviours, event subscriptions and testing helpers
for all five products. Its client wraps the Control API and Events and Query API;
worker adapters implement the Execution Protocol. It delegates scheduling and
authoritative validation to the Erlang engine. Build it with the first Elixir
fixture. Phoenix, Ecto and provider SDKs must not be mandatory engine dependencies;
add framework-specific helpers only where useful.

First qualify a path dependency to an independently buildable engine directory;
then qualify a pinned Git revision/subdirectory dependency in a clean Mix consumer
and a release build. Use Hex packaging when the contract stabilizes. Do not
document `{:loom, path: "../loom"}` against today's standalone umbrella as a
working installation. Mix supports Rebar3 dependencies, path dependencies and
Git subdirectory selection; see the [Mix dependency reference](https://mix.hexdocs.pm/Mix.Tasks.Deps.html).

Library application startup must not implicitly create a default workflow instance.
The host explicitly starts the instance under its supervisor with validated
configuration. The standalone application explicitly selects the coding profile.
An embedded build must succeed without compiling the local native command helper.

## Shared contracts to implement first

The following are contract requirements, not existing function signatures.

1. **Instance and API.** Support graph submission, scoped workflow listing,
   snapshot/event reads, question answers, gate decisions and cancellation. Every
   operation receives an instance reference and trusted host context. Public maps
   have schema versions; records remain internal. Separate product resource,
   product run, Loom workflow, task, attempt and operation IDs. Do not create
   dynamic atoms from user IDs or operation names.
2. **Scope and authority.** Scope includes application, tenant, resource and
   workflow. Host-derived scope is authoritative. Enforce it on reads, writes,
   subscriptions and dispatch; recheck before protected effects and resumption.
   Store actor IDs and authorization references, resolve credentials at execution,
   and fail closed when authorization is unavailable. Give cleanup a bounded
   authority path without authorizing further work. Trusted-local operation must
   be explicitly selected by the standalone profile.
3. **Workflow definition.** Persist definition, schema, adapter/protocol and policy
   versions, input digests and cumulative limits at submission. A deployment must
   resume compatible semantics, explicitly migrate, or suspend with a reason.
   Pin semantics while checking current authorization. Start with host-defined
   graphs; validate model proposals before allowing bounded graph changes.
4. **Atomic workflow commit.** A backend commits the expected-revision state
   transition, ordered events, pending effects/notifications and command outcome
   together. Duplicate scoped command ID plus identical canonical request digest
   returns its original outcome; different input returns a conflict. Replays still
   require current read authorization. Expose backend capabilities and migrations;
   reject weak storage for a durable profile.
5. **Asynchronous execution.** Register bounded typed operations with trusted
   effect semantics. Support submit, inspect/reconcile and cancel. An envelope
   contains scope, workflow/task/attempt identity, stable operation ID, input digest,
   generation/fence, persisted deadline and resource limits. Validate all returned
   results and bound their size. Keep coordinators responsive during remote work.
6. **Recovery and effect receipts.** Dispatch only committed intents. A transport
   retry preserves operation identity; a deliberate new attempt gets a new identity.
   Reconcile running, completed, cancelled, safely retryable or uncertain outcomes.
   Unknown mutating or billable outcomes cannot be blindly retried. The host stores
   a receipt atomically with a product mutation and returns it on duplicate delivery.
   This provides recoverable duplicate-safe effects where the adapter supports
   them, not universal exactly-once execution.
7. **Gates and cancellation.** Bind each gate occurrence to exact candidate/input,
   evidence and objective/policy digests. Host decisions are durable and delivered
   idempotently; changed inputs invalidate relevant approval. Persist cancellation
   requested, effects fenced, execution stopped and cleanup confirmed separately.
   The host effect boundary orders cancellation against acceptance and enforces
   current execution fences. A committed effect must still be reported truthfully.
8. **Capacity, cost and bounds.** Distinguish workflow admission, runnable workers,
   remote execution capacity and budget reservations. Waiting for approval releases
   the execution slot. Reserve, settle and release by stable operation ID; retain
   uncertain usage and prevent replay charges. Bound graph size, repairs, elapsed
   time, pending questions and payloads. Restarts cannot replenish limits.
9. **Events and artifacts.** Provide authorized snapshots and cursor-based ordered
   events with bounded safe projections. Notifications only wake consumers; durable
   history rebuilds their views. Hosts retain raw artifacts and authorize downloads.
   Define cursor expiry, deletion and retention while retaining receipts/tombstones
   for the supported retry and recovery lifetime.

For irreversible or remote effects, a dispatch-time authorization check alone is
insufficient: the host adapter must enforce authority and fencing where the effect
commits. An operation handle and a registry name alone cannot establish ownership.

## Storage and deployment choices

- **All five products:** Mnesia is the authoritative workflow store for each Loom
  instance. ETS may remain for ephemeral development/tests. The PostgreSQL workflow
  backend requested in the original Lydian brief is superseded by this decision.
- **Lydian:** refactor its broker to own worker assignment and execution leases,
  with Loom alone deciding the workflow graph and logical retries. Product records
  and effect receipts remain in Lydian's own persistence layer.
- **Synth and the other products:** product revisions, approvals and effect receipts
  remain product-owned. Using Mnesia for Loom does not require migrating product data.

Use exactly one authoritative workflow store per workflow. Host run rows used for
UI are projections, not a second scheduling authority. Even a shared database does
not make an arbitrary host callback part of Loom's transaction. When stores differ,
both directions need durable delivery intents and effect receipts: host start/gate
delivery and Loom execution dispatch.

Two instances in one VM must have separate process references, logical keys,
context, event queries and capacity. Mnesia infrastructure in that VM is shared:
use instance-scoped keys and host-managed schema lifecycle, rather than promising
an independent Mnesia directory per instance. The adapter must coexist with a
host that already runs Mnesia. Separate BEAM nodes provide separate operational
failure domains when required; logical instance isolation is not a security sandbox.

Qualify Synth first for one Loom node with retained storage. Define process crash,
abrupt VM termination, remote worker loss, partitions and storage loss separately.
Specify the durable acknowledgement boundary, persistent deadlines and clock
assumptions, ownership/fencing, backup/restore and receipt retention. Storage loss
requires documented recovery; multi-node failover needs separate qualification.
Mnesia supports atomic transactions, but using them and qualifying the promised
durability is implementation work; see the [Mnesia reference](https://www.erlang.org/doc/apps/mnesia/mnesia.html).

## Product integration map

These entry points identify code to adapt, not claims that existing code already
satisfies the new contracts.

| Product | First bounded workflow | Keep in the product |
| --- | --- | --- |
| Lydian | Confirmed requirements → draft test → review → host acceptance | Identity, requirements, `Lydian.Execution.Broker`, browser isolation, evidence and release eligibility |
| Synth | Pinned board → compiler validation → bounded repair → persisted candidate → exact approval → conditional acceptance | Rust/compiler operations, revisions, evidence, policy and receipt transaction |
| Clara | Context → draft → review → bounded revision → approved draft | `Clara.Generation.*`, provider integrations, brand rules and content storage; publishing requires a separate authorized effect |
| Atomic | Authorized generation → sandbox build/verification → candidate decision | Sandbox, model gateway, `Atomic.Generation.Session`, verification and deployment authority |
| Parallax | Authorized observation → validation → inference → bounded plan/result | Inference contract/client, uncertainty policy, append-only predictions and operator decisions; preserve the absence of a customer-cluster write path |

Atomic's `Atomic.Generation.Worker` already receives jobs and owned attempts from
`Atomic.Jobs.Dispatcher`. Move generic workflow scheduling and logical attempt
ownership to Loom; retain sandbox execution and worker lease enforcement in Atomic.
Inspect its existing durable dispatch, fencing and reconciliation implementation
as a source of reusable code and tests before building equivalent mechanisms in
Loom. A temporary bridge can expose a whole existing job as one opaque operation,
but that is a migration stage, not the final architecture. Never let both layers
independently retry the same step. Apply this rule to Lydian's broker and every
retained executor: worker delivery/leases are distinct from workflow scheduling.

For Synth, persist the selected engine and workflow ID per run. Existing Temporal
runs retain their owner; route status, decisions and cancellation accordingly.
Enable Loom for explicitly selected new runs only. Rollback changes new admission,
while in-flight runs retain a compatible owner. Drain and reconcile before retiring
Temporal. Keep the engine migration separate from provider/tool rewrites.

## Delivery sequence and completion gates

Use the [implementation backlog](embedded-implementation-plan.md) for code-change
order, dependencies and completion checks. The table below groups requirements
by qualification target; its numbering is not the implementation slice numbering.

| Milestone | Deliverable | Exit evidence |
| --- | --- | --- |
| 1. Embedding boundary | Instance supervision, structured graph API, versioned maps, coding components optional, clean Mix consumer | Two instances run deterministic non-Git graphs with isolated state/capacity/context; no coding runtime starts; standalone regressions pass |
| 2. Durable execution contract | Scoped authorization, atomic Mnesia storage, intents/receipts, asynchronous execution, fences, gates, limits and recovery | Mnesia crash/recovery and duplicate/stale-result tests pass |
| 3. Lydian integration | Host broker/authorization adapter and one authoring workflow | Draft and review survive restart/cancellation; host alone accepts; no duplicate accepted effects or expanded authority |
| 4. Synth integration | Revision-bound gates, real compiler fixture and cross-store receipts | Restart while awaiting approval, approve exact candidate, lose acceptance response, recover one accepted revision even after a later head advance |
| 5. Repeatable adoption | Integration template, compatibility policy, adapter conformance harness and per-product rollout | Clara, then Atomic and Parallax adopt selected workflows with explicit execution ownership and product-specific acceptance tests |

Write the milestone 2 envelope and storage specifications during milestone 1 so
the public API need not be redesigned after the first fixture. Milestone 1 is a
development embedding demonstration, not permission to run protected customer
effects before milestone 2. Scaffold the Lydian-shaped fake fixture immediately;
the real product integration follows qualification of the required backend.

The failure suite must cover concurrent transitions; identical/conflicting commands;
instance/tenant isolation and forged scope; revoked/unavailable authority; crashes
before and after dispatch; abrupt VM restart; still-running remote workers;
duplicate/stale completions; cancellation/acceptance races; lost effect responses;
approval replay and concurrent revisions; missing/malformed validation; no-progress
repair; budget/accounting replay; upgrades; and event projection recovery.

Use controllable fake adapters for failure injection and no paid models for engine
tests. Synth additionally requires real compiler evidence for its acceptance path.
Run standalone coding tests throughout extraction. Qualification of model quality,
browser safety, manufacturing readiness and deployment safety remains product work.

## Immediate next implementation slice

The native draft/review/gate fixture now completes or cancels through the Elixir SDK
in two isolated instances, including a clean consumer release. Next, complete slice
05: a small Phoenix dashboard host with Runs and Run detail using the same SDK and
authorization boundary. Keep legacy standalone API calls working while their
coding configuration migrates to the shared boundary.

After the Lydian and Synth contracts pass, provide a host integration template with
configuration, authorization, execution, receipt handling, event projection and
the shared conformance tests. Keep reusable behaviour in `loom_elixir` so the
template does not become five copied implementations. This is the repeatable unit
each additional product adopts; domain workflows and business rules stay in that
product's repository. Remove replaced orchestration loops after draining their
owned runs, rather than maintaining permanent compatibility with every legacy API.
