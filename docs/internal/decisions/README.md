# Architecture decisions

Decisions explain the rationale for lasting architecture choices. Status notes
reflect the current checkout; original context and acceptance criteria remain
dated records. Use [Architecture](../architecture.md) and the
[current roadmap](../roadmap.md) for implemented behavior and remaining work.

## Current decisions

| Decision | Status |
| --- | --- |
| [ADR 0004: Separate the Loom engine from clients and execution adapters](0004-embedded-engine-and-public-interfaces.md) | Accepted; implemented |
| [ADR 0006 — Loom Code consumes the public SDK in Elixir](0006-native-elixir-loom-code.md) | Accepted; implemented |
| [ADR 0008 — Add optional OpenTelemetry tracing alongside existing metrics](0008-optional-opentelemetry-tracing.md) | Accepted; implemented |
| [ADR 0009 — Offer a shared Loom service alongside embedded Loom](0009-shared-loom-service.md) | Accepted; implemented |
| [ADR 0010 — Integrate Airlock for sandboxed agent execution](0010-airlock-agent-execution.md) | Accepted; adapter implemented, live provider qualification deferred |
| [ADR 0011 — PostgreSQL as Loom's single durable store](0011-postgresql-single-durable-store.md) | Accepted; implemented, durable runtime transition complete |
| [ADR 0012 — Atomic consumes Loom and Airlock as a shared execution platform](0012-atomic-as-loom-service-client.md) | Accepted direction; production migration deferred |
| [ADR 0013: PostgreSQL-arbitrated coordinator failover](0013-coordinator-failover.md) | Accepted; implemented with bounded qualification |
| [ADR 0014: One server, with deployments it remembers](0014-one-server-live-deployments.md) | Accepted; in progress |

## Retired decisions

The terminal application, standalone-first architecture, former coding application
and Mnesia runtime decisions are [archived](../../archive/decisions/README.md).
ADR 0002 was withdrawn; its proposal remains in Git history.

## Format and maintenance

Use the next four-digit number, a status/date, context, decision, consequences and
relevant alternatives. Update implementation status explicitly. When the decision
itself changes, add a new record and mark the old one superseded. Do not maintain
another feature backlog here.
