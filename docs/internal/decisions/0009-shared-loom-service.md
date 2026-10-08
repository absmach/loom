# ADR 0009 — Offer a shared Loom service alongside embedded Loom

**Status:** Accepted; implemented
**Date:** 2026-09-21
**Extends:** [ADR 0004](0004-embedded-engine-and-public-interfaces.md)'s deployment options;
the embedded engine and public-interface boundaries remain in force.
**Related:** [Product architecture](../../archive/design/loom-product.md),
[dashboard roadmap](../../archive/design/dashboard-roadmap.md),
[storage boundaries](../../archive/decisions/0007-mnesia-storage-and-growth-boundaries.md),
[optional tracing](0008-optional-opentelemetry-tracing.md)

**Storage update, 2026-09-25:** [ADR 0011](0011-postgresql-single-durable-store.md)
is implemented: PostgreSQL is the only durable runtime. The
[transition](../../archive/design/postgresql-transition.md) is complete for its revised scope.
The Mnesia paragraph below preserves the original decision and is superseded.

**Atomic integration update, 2026-09-25:** [ADR 0012](0012-atomic-as-loom-service-client.md)
selects Atomic as an API client of Loom plus Airlock, with removal of Atomic
orchestration after cutover. The [integration design](../../archive/design/loom-airlock-atomic.md)
records ownership, diagrams and delivery slices. Product workers and credentials
may be hosted by the platform or application; product policy remains product-owned.


> Status update, 8 October 2026: The shared server, independent client and remote worker runtime are implemented. See [Loom Server](../../../packages/loom_server/README.md).
> The original decision context and acceptance criteria below are retained as history.

## Context

An owner may operate several agentic applications and want them all to use one
Loom deployment for workflow coordination, history, approvals and operational
visibility. Requiring an embedded engine in every application imposes separate
deployment and operational responsibilities. A shared service is a useful product
evolution for this use case, with potential for private and hosted deployments.

Today Loom supplies an embedded engine, Elixir SDK, dashboard and scoped instances.
The authenticated remote-host example qualifies a bounded execution fixture; it
does not provide a general production client API, remote-worker service or qualified
multi-tenant deployment. Existing logical isolation is a foundation for service
work, not evidence of resource isolation or high availability.

## Decision

Support two deployment modes built on the same engine and execution semantics:

| Mode | Ownership and integration |
| --- | --- |
| Embedded Loom | Each application supervises its own instance and optionally mounts the dashboard through the Elixir SDK |
| Loom Server (planned) | A standalone host exposes authenticated network interfaces so independent applications can share a Loom deployment and a dashboard with scoped access |

```mermaid
flowchart LR
    A["Agentic application A"] --> L["Shared Loom service"]
    B["Agentic application B"] --> L
    D["Dashboard with scoped access"] --> L
    L <-->|"Execution Protocol"| WA["Application A workers"]
    L <-->|"Execution Protocol"| WB["Application B workers"]
```

Applications continue to own workflows, business rules, acceptance criteria,
workers, model credentials and product artifacts. Loom owns coordination and its
durable state. Workers may run with their applications and use local model CLIs;
central coordination does not require paid model APIs or central model credentials.

Loom Server must consume the existing Control API, Events and Query API, and
Execution Protocol. Network clients must preserve those semantics without adding
a second scheduler or exposing private engine records. Exact transports, client
languages and packaging remain design decisions. Existing in-process authorization,
operation registration and artifact/evaluation callbacks need explicit service
integration contracts; wrapping SDK calls in HTTP is insufficient by itself.

## Required service work

- Authenticated, versioned command/query/event interfaces, reconnectable observation,
  idempotent commands and clear compatibility rules for network clients.
- Application and worker identities mapped to trusted scope, operation permissions
  and allowed resources. Browser parameters and worker-supplied tenant IDs cannot
  establish authority. Define the mapping between applications, tenants and instances.
- Versioned workflow and operation registration, plus scoped product evidence,
  artifact and approval integrations. Application-specific executable code must
  not become unrestricted code loading in the shared server.
- Durable remote dispatch and completion, duplicate handling, execution generations,
  liveness/reconnection, cancellation and reconciliation. Lost connectivity must
  preserve uncertain effects, receipts, reservations and original budgets.
- Application quotas, admission fairness, worker routing and bounded retention,
  with measured behavior when one application exhausts its allowance.
- A deployable distribution with configuration, credentials, upgrades, health checks,
  backup/restore and operational documentation. Integrate the planned optional
  tracing work before broader remote-executor qualification.

Mnesia remains the storage decision under ADR 0007. Service workloads must be
measured against its growth limits and reconsideration triggers. This decision
does not select a new database, require Kubernetes, FluxMQ or Propeller, or establish
a distributed failover profile. Hosted SaaS, pricing and licensing remain separate
product decisions.

## First service milestone and acceptance

Deliver a bounded, self-hosted shared deployment used by **two independent
applications**, with separate worker processes and credentials and one dashboard.
Use the existing single-owner recovery profile as a starting boundary; publish the
actual supported service profile and its limits when qualified.

1. Both applications submit and observe workflows over the service boundary,
   without embedding the coordinator in either application. Include a coding and
   a non-coding fixture through the same public contracts.
2. Test colliding application-local IDs and forged scopes. Each application can
   inspect and control only its permitted work; an explicitly authorized operator
   can observe both through the shared dashboard. Recheck revoked permissions.
3. Interrupt the server and workers, disconnect transport, duplicate delivery and
   lose a completion response. Recover the original attempts and receipts, retain
   budgets and evaluations, reject stale results and preserve uncertainty until
   reconciled. Cancellation requests must not imply unverified remote cleanup.
4. Exhaust one application's quota and demonstrate the documented admission and
   fairness behavior for the other application. Measure shared resource limits.
5. Qualify packaging, client/server compatibility, restart, backup/restore and
   upgrades against one candidate. Preserve the embedded consumer regression suite.

These checks use deterministic workers or local executable fixtures; no billable
LLM calls are required. Public multi-tenant SaaS security, multi-node failover and
large-scale operation require additional qualification beyond this first milestone.

## Consequences and sequencing

One deployment can consolidate operations across many products and enable clients
outside the BEAM ecosystem. Embedded users retain independent deployments and
local supervision. Shared service users acquire network dependencies and a shared
failure/resource boundary, so authorization, fairness and recovery become explicit
release gates.

Record this as a separate planned service delivery track. Current D6 acceptance and
previously qualified D3–D5 profiles are unchanged. This decision authorizes the
product direction; it neither marks the service implemented nor replaces the current
implementation checkpoint. A detailed service backlog and transport contracts are
required before service implementation is scheduled.

## Competitive research input

Kestra is an explicit competitor to study for the future service/SaaS variant.
The [roadmap research note](../../archive/design/dashboard-roadmap.md#product-evolution--shared-loom-service-planned)
records areas to learn from and a proposed failure/recovery comparison. Evaluate
useful ideas against Loom's contracts and deployment needs, with release/edition
boundaries stated. This later research does not interrupt current D6 delivery.
