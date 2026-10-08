# Lessons from Temporal and Argo Workflows

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

**Reviewed:** 2026-09-18. **Direction:** continue building Loom as an embedded
Erlang/Elixir workflow engine. Use established systems as design references and
comparison targets. Kubernetes remains an optional deployment environment.

This document selects ideas and acceptance criteria; it does not mark features
implemented or establish competitive parity. Sources below describe documented
capabilities, not independently measured reliability or performance. The proposed
Loom behavior is our design, not a claim about missing competitor features.

## Product target

Make Loom exceptionally good at operating durable agent workflows inside a product:
understand why work is waiting, inspect the exact candidate being approved, recover
from ambiguous effects, and account for every attempt. Keep ordinary services,
compilers and deterministic operations equally supported.

The embedding model, public SDK and optional dashboard remain central. Mnesia is
the durable store. Neither a Kubernetes dependency nor a replacement execution
engine is introduced by this plan. Relative superiority must be demonstrated in
specific scenarios; it cannot be inferred from architecture or feature counts.

## Ideas to adapt

### 1. Upgrade compatibility for running workflows

Temporal supports pinning workflows to worker deployment versions and controlled
rollout of new versions. See [Worker Versioning][temporal-versioning].

Loom already pins operation/policy versions, but pinning names alone does not ensure
that compatible code remains available. The recent Loom Code v2 boundary makes
this an immediate operational concern. Add a compatibility inventory showing which
active or recoverable workflows require each registered version, and a deployment
preflight that reports unavailable implementations. Later, qualify routing to
compatible worker deployments before offering automated rollout controls.

**Acceptance:** a v1 run suspended across a v2 deployment either resumes using its
qualified v1 implementation or stays blocked with an actionable reason. No silent
version substitution. Test mixed versions, rollback and removed registrations.

### 2. A public workflow testing harness

Temporal's SDK testing tools provide time skipping and history replay checks for
workflow compatibility. See [Testing][temporal-testing].

Package Loom's existing deterministic fixtures and crash tests into reusable SDK
test helpers. Provide controlled time, fake operations, injected completion races
and assertions over durable state. Start with timer/recovery tests and a corpus of
persisted runs loaded by new releases. Loom's state-machine persistence is not
Temporal's workflow-code replay model; restoring fixtures must not be advertised
as equivalent replay. A future history simulator needs its own completeness contract.

**Acceptance:** test a long retry delay without a long wall-clock wait, reproduce
lost acknowledgements and duplicate completions, and detect incompatible persisted
contracts. Test mode cannot invoke real operations accidentally. Keep real-time,
abrupt-VM and storage durability checks alongside simulated tests.

### 3. Explainable concurrency and fair admission

Argo exposes workflow/template synchronization using mutexes and semaphores, with
queued lock requests. See [Synchronization][argo-sync].

Build on Loom's durable outstanding-operation reservations. Expose authorized wait
reasons, held capacity and relevant limits through public queries. Add generic
resource keys for constrained repositories, devices or services only with clear
ownership. Define fair admission and starvation bounds explicitly; priority alone
is not fairness. Limit changes must be audited commands.

**Acceptance:** concurrent workflows respect the configured limit across restart;
uncertain work retains its reservation. A user can explain a blocked step without
reading private tables. Tests cover noisy tenants, cancellation and capacity changes
without leaking another tenant's workflow identities.

### 4. Reusable composition and bounded fan-out

Argo provides reusable workflow templates and DAG composition. See
[Workflow Templates][argo-templates] and [DAGs][argo-dag].

First add SDK composition that expands reusable definitions into an immutable,
validated graph at submission. That fits Loom's existing fixed-DAG execution model.
Later qualify child workflows and runtime fan-out as separate contracts: stable
child identities, bounded counts, cumulative budgets, cancellation propagation,
parent/child authority and explicit partial-failure behavior.

**Acceptance:** duplicate submission cannot create duplicate children; partial
failure has a defined join outcome; graph expansion cannot bypass authorization,
deadline, budget or repair limits. A non-coding product and Loom Code reuse the
same composition API. Runtime graph mutation is not implied by SDK templates.

### 5. Durable external messages and human waits

Temporal distinguishes asynchronous Signals, read-only Queries and tracked Updates.
See [Workflow message passing][temporal-messages].

Loom's gates, commands and queries are the starting point. Generalize external input
into typed, scoped messages with durable acceptance receipts, correlation and an
explicit distinction between accepted and applied. This supports a human reply or
external result arriving while a workflow is waiting. Transport adapters remain
separate from the engine contract.

**Acceptance:** duplicate, late, reordered and unauthorized messages have defined
outcomes across restart. Race a reply with cancellation and timeout. An acknowledged
message cannot disappear; receipt retention and replay windows are explicit.

### 6. Bounded history for long-lived work

Temporal's Continue-As-New creates a new run with fresh history while carrying
forward selected state. See [Continue-As-New][temporal-history].

Complete Loom's existing history/accounting lifecycle qualification first. Later
consider explicitly linked successor runs for long-lived workflows, with a clear
checkpoint boundary and queryable lineage. This differs from Loom's current
continuation of never-dispatched steps within the same workflow.

**Acceptance:** successor creation is atomic and idempotent; outstanding effects
cannot be orphaned. History rollover cannot reset cumulative budgets or repair
limits, discard late usage receipts, or grant broader authority. Retention tests
prove bounded active storage while preserving required recovery evidence.

### 7. Safe reuse of deterministic results

Argo supports step memoization and notes that workflow authors remain responsible
for the suitability of cached steps. See [Step Level Memoization][argo-cache].

Offer opt-in reuse only for qualified deterministic operations. A cache identity
must bind scope, operation version, canonical inputs and declared dependency
versions. Preserve source-attempt provenance and recheck current read/use authority.
An operation being read-only does not make its output deterministic or timeless.
External mutations and paid agent calls must not become cacheable by default.

**Acceptance:** changed dependencies or revoked authority invalidate reuse;
cross-tenant results cannot leak. Distinguish reused results from executed attempts
and distinguish measured savings from estimates. Stale artifacts fail explicitly.

## Delivery order

These are candidate slices within and after the existing roadmap, not extra gates
silently added to D3. Each requires a scoped design before implementation.

| Order | Work | Roadmap placement |
| --- | --- | --- |
| 1 | Finish import, remote delivery/fencing and history/accounting qualification | Existing D3 gates remain first |
| 2 | Extract reusable failure/clock test helpers; qualify version compatibility | D3 test infrastructure and slice 09; rollout UI follows later |
| 3 | Wait reasons, capacity explanations, latency and usage visibility | D4; fair admission commands extend D5 |
| 4 | Immutable SDK templates, durable external input, explicit schedule semantics | Post-D3 design; coordinate with D5 and product integration findings |
| 5 | Child workflows, bounded fan-out, successor runs and qualified result reuse | Separate post-D3 proposals driven by demonstrated product needs |

The first implementation checkpoint following this review was
[standalone-to-scoped import](standalone-import.md), now qualified for supported
generic records. Use its recovery fixtures as input to the compatibility corpus.
The [implementation backlog](embedded-implementation-plan.md#next-implementation-checkpoint)
owns the current next checkpoint.

## Evidence for excellence

Create reproducible scenarios before claiming an advantage:

- **Recovery:** kill the host after an external effect and before its acknowledgement;
  record duplicate effects, lost accepted commands, remaining uncertainty and recovery
  steps. Equivalent host idempotency/receipt adapters must be disclosed for each engine.
- **Operator usability:** measure time and actions to explain a waiting step, inspect
  an approved candidate and recover an interrupted run, including keyboard access.
- **Load:** report admission and query p50/p95/p99, throughput, queue wait by tenant,
  process memory, durable storage growth and recovery duration at increasing load.
- **Developer experience:** measure setup and integration effort for the same coding
  and non-coding workflow, including deployment and upgrade requirements.
- **Long-lived work:** measure timer accuracy, compatibility across releases, retained
  history size and accounting after retries, repairs and late receipts.

Record pinned engine versions, hardware, storage flush settings, concurrency, payload
sizes and failure injection points. Separate embedded single-node tests from cluster
tests and include infrastructure costs. Establish Loom baselines before setting
regression budgets. Publish raw measurements and unknowns; no parity percentages or
performance targets without a baseline. Use deterministic operations; live provider
qualification remains separate and uses the authorized local CLI workflow.

[temporal-versioning]: https://docs.temporal.io/production-deployment/worker-deployments/worker-versioning
[temporal-testing]: https://docs.temporal.io/develop/go/best-practices/testing-suite
[temporal-messages]: https://docs.temporal.io/encyclopedia/workflow-message-passing
[temporal-history]: https://docs.temporal.io/workflow-execution/continue-as-new
[argo-sync]: https://argo-workflows.readthedocs.io/en/latest/synchronization/
[argo-templates]: https://argo-workflows.readthedocs.io/en/latest/workflow-templates/
[argo-dag]: https://argo-workflows.readthedocs.io/en/latest/walk-through/dag/
[argo-cache]: https://argo-workflows.readthedocs.io/en/latest/memoization/
