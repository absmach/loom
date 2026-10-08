# ADR 0004: Separate the Loom engine from clients and execution adapters

**Status:** Accepted; implemented
**Date:** 2026-09-16
**Supersedes:** ADR 0003's standalone-only application boundary. Preserve the
standalone coding product and its regression coverage.
**Extension (2026-09-21):** [ADR 0009](0009-shared-loom-service.md) accepts a shared
service as a deployment option alongside embedded Loom. The original
initial-delivery scope below remains historical; the engine and interface boundaries
remain in force.


> Status update, 8 October 2026: Embedded engine, public SDK and shared service interfaces are implemented. See [Architecture](../architecture.md).
> The original decision context and acceptance criteria below are retained as history.

## Context

Clara, Lydian, Synth, Atomic and Parallax need common orchestration while owning
their workflows, execution infrastructure and business rules. All five products
are under common ownership and may be refactored to use consistent contracts.
The user accepted a general Loom architecture with independent control, execution
and observation interfaces, beginning with an embedded Elixir integration.

## Decision

```mermaid
flowchart TD
    A["Elixir SDK · CLI · HTTP · MCP · Webhooks"] --> B["Control API"]
    B --> C["Loom engine"]
    C <-->|"Execution Protocol"| D["Agents · Compilers · Browsers · Services"]
    C --> E["Events and Query API"]
    E --> F["Dashboards · LiveView · Notifications"]
```

These are logical boundaries, not separate required services. The **Control API**
receives commands; the **Execution Protocol** dispatches operations and accepts
their results; the **Events and Query API** provides scoped observations. Use
these names consistently in documentation and integration guides. Dashboard
actions also go through the Control API.

- Keep the engine in Erlang/OTP. It owns workflow lifecycle, dependencies, logical
  attempts, waits, bounded retries/repair, cancellation and recovery.
- Target Loom as independent infrastructure for agentic AI development. The owned
  products are initial consumers and qualification environments. Architecture and
  implementation quality, a coherent SDK and operational visibility are explicit
  product priorities; comparisons with Hatchet and Oban require reproducible evidence.
- Provide `loom_elixir` as the official Elixir SDK: idiomatic API, supervision
  helpers, workflow builders, adapter behaviours, subscriptions and test support.
  The SDK calls the embedded engine directly; it does not duplicate its scheduler.
- Each product runs its own instance, with isolated state, scope, context and
  capacity. Sharing the SDK does not require a central service or shared database.
- Use Mnesia for durable workflow state in every product. ETS may remain for
  ephemeral development/tests. The user selected this common backend over the
  PostgreSQL workflow backend requested in the original Lydian brief. No second
  durable backend or cross-backend conformance suite is in scope. Product databases
  and their atomic effect receipts remain product-owned.
- Products define workflows, authorize operations and own execution capabilities,
  validation, artifacts and acceptance of product effects. Existing workers remain
  usable through adapters. An adapter owns execution, not a competing workflow loop.
- Loom defines the shared engine architecture and contracts. Every product,
  including Lydian, adapts to them. Product briefs inform use cases and acceptance
  tests; their implementation preferences do not override this decision.
- Keep public contracts versioned and internal records private. Scope, atomic
  state/event/intent commits, idempotency, execution reconciliation and bound
  approval are required before claiming durable embedded product execution.
- Keep coding optional and independently consumable through public interfaces.
  Its planner, Git operations, coding agents and specialized UI may be distributed
  separately, including in a `loom-coding` repository after extraction.
- Provide `loom_dashboard` as an optional Phoenix LiveView package using the same
  SDK and public APIs. Mount it inside each host under host authorization. Keep
  the engine free of Phoenix dependencies and direct UI access to workflow storage.
- Keep SDK and dashboard packages in this repository initially as independent Mix
  projects alongside the existing Rebar3 build. Their proposed locations are
  `packages/loom_elixir`, `packages/loom_dashboard` and a development consumer at
  `examples/dashboard_host`. Package creation is subsequent implementation work.

## Initial delivery scope

Deliver embedded engine supervision, the Elixir SDK, existing-worker adapters and
an optional dashboard. Start with deterministic fixtures, then qualify Lydian and
Synth. Build the dashboard's run list and run detail around those fixtures, followed
by approvals and operational views. Preserve standalone coding tests throughout.

HTTP/webhook entry adapters and a remote server distribution are future extensions,
not prerequisites. Existing CLI/MCP clients can be adapted to the public boundary
as extraction proceeds. FluxMQ and Propeller remain explicitly deferred.

## Consequences

- Products share orchestration implementation while retaining independent data and
  deployments. Integration packages can be distributed without the coding product.
- Strong public contracts and conformance tests become essential: native embedding
  alone provides neither tenant authorization nor duplicate-safe external effects.
- Engine, SDK and dashboard can evolve together in one repository without forcing
  every engine consumer to install UI or execution dependencies.
- This decision expands the product boundary; it does not assert that the current
  global services, store operations or coding supervision already meet the target.
- The commercial positioning and competitor comparisons remain hypotheses to
  evaluate. Hatchet and Oban Web are dashboard references, not new dependencies.

## Supporting plans

- [Sequenced embedded implementation backlog](../../archive/design/embedded-implementation-plan.md)
- [Embedded integration requirements and milestones](../../archive/design/embedded-loom.md)
- [Canonical product architecture, SDK and dashboard design](../../archive/design/loom-product.md)
- [Original Lydian and Synth briefs](../../archive/design/integration-briefs/README.md)
