# Architecture decisions

This directory records decisions that materially affect Loom's structure or long-term development.
Decision records explain why a choice was made; current behavior belongs in the operator and architecture
guides.

## Index

- [ADR 0001: Keep the terminal UI as a separate umbrella application](0001-terminal-ui-application.md)
- [ADR 0003: Build standalone Loom first](0003-standalone-erlang-first.md)
- [ADR 0004: Separate the Loom engine from clients and execution adapters](0004-embedded-engine-and-public-interfaces.md)
- [ADR 0005: Extract the coding application from the generic library](0005-loom-code-application.md) (superseded by ADR 0006)
- [ADR 0006: Loom Code consumes the public SDK in Elixir](0006-native-elixir-loom-code.md)
- [ADR 0007: Keep Mnesia with explicit storage and growth boundaries](0007-mnesia-storage-and-growth-boundaries.md) (superseded by ADR 0011; runtime removed)
- [ADR 0008: Add optional OpenTelemetry tracing alongside existing metrics](0008-optional-opentelemetry-tracing.md) (implementation pending)
- [ADR 0009: Offer a shared Loom service alongside embedded Loom](0009-shared-loom-service.md) (product evolution accepted; implementation pending)
- [ADR 0010: Integrate Airlock for sandboxed agent execution](0010-airlock-agent-execution.md) (direction accepted; integration pending)
- [ADR 0011: PostgreSQL as Loom's single durable store](0011-postgresql-single-durable-store.md) (implemented; transition complete for the revised development scope)
- [ADR 0012: Atomic consumes Loom and Airlock as a shared execution platform](0012-atomic-as-loom-service-client.md) (direction accepted; implementation pending)
- [ADR 0013: PostgreSQL-arbitrated coordinator failover](0013-coordinator-failover.md) (implemented; qualification in batch 3)

ADR 0002 was withdrawn with the external-service migration. Its proposal remains in Git history;
ADR 0003 records the replacement decision.

## Format

New records should use the next four-digit number and contain:

- status and date;
- context;
- decision;
- consequences, including tradeoffs;
- alternatives considered when useful.

Accepted records are not silently rewritten when a decision changes. Add a new record and mark the old
one superseded.
