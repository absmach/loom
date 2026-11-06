# ADR 0010 — Integrate Airlock for sandboxed agent execution

**Status:** Accepted; adapter implemented, live provider qualification deferred
**Date:** 2026-09-22
**Related:** [Generic engine boundaries](0004-embedded-engine-and-public-interfaces.md),
[shared service evolution](0009-shared-loom-service.md),
[product architecture](../../archive/design/loom-product.md),
[D6 scope](../../archive/design/dashboard-roadmap.md#d6--agent-operations-and-product-extensions)

**Integration update, 2026-09-25:** [ADR 0012](0012-atomic-as-loom-service-client.md)
selects Loom plus Airlock as Atomic's shared execution platform. Atomic will call
Loom APIs and retire its replaced scheduler. The
[integration design](../../archive/design/loom-airlock-atomic.md) includes a refreshed source
review at Airlock `b0712c66fe2cb3cec98af1b58300314e03e129ea`, target diagrams,
worker/gateway authority and the durable usage-capture gap. The inspection below
is retained as the original basis for this decision.


> Status update, 8 October 2026: The Airlock adapter and deterministic contracts are implemented. Production provider execution, cancellation and accounting still require deployment evidence. See [Airlock](../../../packages/loom_airlock/README.md).
> The original decision context and acceptance criteria below are retained as history.

> Implementation update, 6 November 2026: The independent Airlock adapter includes
> runtime bindings, observed cleanup, stable-call reservations/capture, bounded
> recovery and retryable product settlement/no-start acknowledgements. See the
> [current maintainer reference](../execution-accounting.md). The original inspection
> and planned-work wording below describe the decision at the time, not the current
> backlog. Live provider/runtime qualification remains deployment-specific.

## Context

The user selected Airlock (`~/ideas/airlock`) for a later integration that deploys
individual agents in sandboxes and gathers information from them. Loom's dashboard
must remain generic: deployers supply normalized evidence through public contracts,
and adding an agent must not require changes to the dashboard or engine.

Read-only inspection of the local Airlock checkout at revision
`eecee08411ecdade9065014a11bd83c4aeee2a64` found:

- `Airlock.Runner` interfaces for sessions, execution/streaming, workspace transfer,
  capability reporting and provider-dependent attachment/recovery.
- `Airlock.AttemptAuthorizer` for current attempt status and an opaque ownership fence.
- `Airlock.ModelGateway.Host` hooks for attribution, admission and completed model-call
  reports. The recording callback's return value is ignored and exceptions are caught;
  it is not a durable delivery acknowledgement.
- Pluggable Kubernetes, Firecracker and development Host runners. Isolation comes
  from the configured runtime; the Host runner provides none. Airlock adds credential,
  egress and session-lifecycle controls around that execution boundary.

These are inspected interfaces, not a qualified Loom–Airlock integration. Source
locations in the Airlock repository: `README.md`, `docs/ARCHITECTURE.md`,
`lib/airlock/runner.ex`, `lib/airlock/attempt_authorizer.ex` and
`lib/airlock/model_gateway/host.ex`.

## Decision

Use Airlock as the planned execution integration for deploying agents in sandboxes
and collecting their execution evidence. Keep an adapter between the systems:

```mermaid
flowchart LR
    L["Loom workflows and durable state"] <-->|"Public execution contracts"| I["Host integration adapter"]
    I <-->|"Sessions and evidence"| A["Airlock"]
    A <-->|"Configured runner"| S["Sandboxed agents"]
    L -->|"Generic authorized queries"| D["Loom dashboard"]
```

| Component | Owns |
| --- | --- |
| Loom | Workflow orchestration, attempt identity/state, approvals, retry/recovery rules, reservations and authorized evidence history |
| Airlock and its runtime | Agent execution sessions, sandbox provisioning through a runner, capability enforcement, output collection and workspace transfer |
| Host integration adapter | Mapping Loom attempts to Airlock sessions, current authority/fences, agent-specific normalization, redaction and reliable evidence delivery |
| Loom dashboard | Generic presentation of events, usage, attribution, evaluations, artifacts and permitted workflow controls |

Agent-specific command formats and evidence extraction live on the execution side
of this boundary. Airlock's model-gateway hooks can supply evidence for calls routed
through that gateway; arbitrary CLI output still needs a producer to normalize it.
Missing provider evidence remains unknown. No dashboard provider parser or direct
dependency on Airlock is required.

## Integration work, when scheduled

Bind trusted instance/scope and exact workflow/step/attempt identity to the Airlock
session and execution owner. Map current authority and ownership fences through
public Loom interfaces. Session creation, stop requests and transport acknowledgement
must not be confused with verified workflow completion or stopped external effects.
Qualify duplicate dispatch, lost replies, cancellation, owner loss and reconciliation
against the selected runner's actual capabilities.

Translate streamed events, results, usage, model/environment attribution and artifact
references into the shared evidence contracts. Distinguish per-call observations
from complete attempt reports and verified charges. Late/corrected usage must use
generic ingestion semantics, not an Airlock-only accounting path. Where durable
recording is needed, provide retryable delivery with stable identities around the
gateway's best-effort reporting hook. Keep artifact byte storage and access host-owned.

First qualify deterministic agents through the adapter: two different agent shapes,
one coding and one non-coding workflow, the same dashboard, and no engine/UI changes
for either producer. Then qualify the chosen sandbox runner, recovery and evidence
delivery together. Provider calls are not necessary for initial conformance tests.

## Consequences

Airlock integration is planned work, not a D6 completion requirement. D6's generic
contracts should support it while remaining usable by other execution hosts. Loom
Code's existing local adapters remain optional consumers until execution is migrated
deliberately; no existing deployment is silently switched to Airlock.

Embedded Loom can integrate with Airlock before a shared Loom service exists. The
future service can use the same boundary with its separately qualified remote
delivery contracts. This decision introduces no Airlock dependency into the engine
or dashboard and does not choose Kubernetes, Firecracker or a service transport for
every deployment. FluxMQ and Propeller remain separate deferred options.
