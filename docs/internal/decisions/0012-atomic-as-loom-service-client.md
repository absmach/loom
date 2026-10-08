# ADR 0012 — Atomic consumes Loom and Airlock as a shared execution platform

**Status:** Accepted direction; production migration deferred
**Date:** 2026-09-25
**Extends:** [Shared Loom service](0009-shared-loom-service.md) and
[Airlock execution](0010-airlock-agent-execution.md)
**Updates:** Atomic's deployment and ownership direction in the
[product architecture](../../archive/design/loom-product.md)
**Design:** [Loom, Airlock and Atomic](../../archive/design/loom-airlock-atomic.md)


> Status update, 8 October 2026: Compatibility controls have recorded qualification, but this Loom release does not require an Atomic production migration or legacy retirement. That work belongs in the owning application repository. See [Current roadmap](../roadmap.md).
> The original decision context and acceptance criteria below are retained as history.

## Context

Atomic already uses Airlock, but also implements its own durable job dispatcher,
attempt lifecycle, heartbeat management, retry and reconciliation. Keeping that
orchestrator alongside Loom would duplicate responsibility and prevent Atomic
from becoming a normal client of the shared platform.

The agreed endpoint is a shared backbone for distributed agentic applications:
Loom coordinates work, Airlock executes agents in configured runtimes, and Atomic
consumes the platform through APIs. Embedded Loom remains supported for other
consumers; it is not the selected target deployment for Atomic.

## Decision

Loom is the sole orchestration authority for migrated Atomic workflows. Atomic
submits requests, observes progress, requests cancellation and supplies versioned
product operations. It does not independently claim, retry, recover or finalize
Loom-owned attempts. Remove Atomic's replaced scheduler and execution lifecycle
code after legacy work drains and its remaining callers have migrated.

Airlock runs behind an execution adapter in worker processes. It supplies session,
runner, workspace, credential and model-gateway capabilities; it does not become
a second workflow scheduler. Worker deployment can be platform-operated or
application-operated without changing orchestration ownership.

Atomic retains product state and policy: identities, permissions, entitlements,
generation instructions, verification meaning, source versions, artifacts and
authorized publication. Its APIs enforce app-mutation fencing and business
preconditions transactionally. Loom execution authority and Atomic app-mutation
authority are related but distinct; neither an instance-owner token nor a remote
status check alone replaces Atomic's mutation checks.

Use a staged cutover. Persist one orchestration owner per generation request,
route new selected requests to Loom, and drain existing Atomic-owned work. This
is a temporary migration arrangement with a removal gate, not the target topology.
Transport redelivery and Atomic's transactional outbox may retry delivery of the
same command; only Loom decides whether to start another execution attempt.

## Consequences

- Atomic becomes smaller and consumes the same public platform contracts as other
  applications. Product workers can retain Atomic-specific code without owning a
  scheduler, and Atomic need not adopt Loom Code's coding graph.
- The service needs durable submission, completion and event contracts, scoped
  authentication, worker authority, cancellation and recovery before cutover.
- Atomic and Loom use separate transactions. Stable operation identities, durable
  receipts and reconciliation must recover lost replies without repeating accepted
  business mutations. There is no assumed distributed database transaction.
- Account/global admission must be preserved through Loom capacity control and
  Atomic policy APIs. Model-call billing needs durable evidence capture beyond
  Airlock's current best-effort completion callback.
- Moving generation orchestration does not remove Atomic's managed-workspace
  single-owner requirement or its current worker-local preview routing limits.
  Those are separate product runtime changes.

## Alternatives considered

Embedding Loom in Atomic remains technically possible, but does not meet the
selected shared-service direction. Retaining Atomic's orchestrator behind an
opaque Loom job can serve only as a temporary legacy boundary: it is not the
completed migration. Replacing Atomic's domain checks with Loom workflow success
would weaken authorization and transaction safety and is rejected.
