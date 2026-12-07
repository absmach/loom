# ADR 0011 — PostgreSQL as Loom's single durable store

**Status:** Accepted; implemented, durable runtime transition complete
**Date:** 2026-09-22
**Supersedes:** [ADR 0007](../../archive/decisions/0007-mnesia-storage-and-growth-boundaries.md) as the future storage direction
**Implementation plan:** [PostgreSQL transition](../../archive/design/postgresql-transition.md)


> Status update, 8 October 2026: PostgreSQL is the only durable runtime, currently schema 21 (journal entries and run streams added 22 November 2026, durable memory 1 December 2026, discovery flags and attempt builds 6 December 2026). Legacy import/export is isolated offline tooling. See [Configuration](../../configuration.md).
> The original decision context and acceptance criteria below are retained as history.

## Context

D1–D6 are complete on the qualified embedded Mnesia profile. The planned shared
Loom service changes the operational requirements: customer history, reporting,
independent application processes, recovery procedures and eventual multi-tenant
operation. The user chose one durable backend rather than maintaining PostgreSQL
and Mnesia implementations indefinitely.

The storage facade helps isolate the change, but the current implementation is not
backend-neutral in all important places. Effects, cancellation fences, sender
outboxes, imports, boot configuration, examples and recovery fixtures use Mnesia
directly. Transaction and missing-key locking behavior must be preserved explicitly.

## Decision

1. PostgreSQL will be the only supported durable backend for both embedded Loom and
   the future Loom Server. Embedded means an in-process orchestration library; it
   will require an external PostgreSQL database.
2. Keep the generic Erlang/OTP engine, Elixir SDK and dashboard. Put the PostgreSQL
   driver, SQL, pooling, codecs and migrations behind the storage/host-effect boundaries.
   Do not introduce Ecto or product code into the Erlang engine.
3. PostgreSQL owns workflow state, execution intents, events, command receipts,
   reservations, measurements and audit evidence. There is one authority for these
   records; no Mnesia/PostgreSQL dual writes or historical replication subsystem.
4. Large artifact bytes remain host-owned, commonly in object storage. PostgreSQL
   stores references and bounded evidence; database restore does not restore external effects.
5. Replace Mnesia-specific effects and outbox helpers as part of the transition.
   Preserve effect/receipt atomicity when host business writes use the same PostgreSQL
   transaction. Separate databases and remote services still require explicit delivery,
   idempotency, fencing and reconciliation contracts.
6. Mnesia remains the working implementation only until migration and qualification
   pass. Preserve its original data/backups and a pinned offline export tool; remove
   its production backend and dependency from the final PostgreSQL release.
7. ETS may remain an internal ephemeral unit-test aid. It is not an advertised durable
   alternative, nor evidence for PostgreSQL isolation, persistence or concurrency.
8. The first PostgreSQL release retains one active engine owner per instance. Enforce
   this across processes and fence stale owners; do not infer active-active or automatic
   failover support from the database choice.

The supported initial database profile is PostgreSQL 18.6, pinned to a tested
container digest. PG-1 qualifies native Erlang driver `epgsql` 4.8.0 with
`pooler` 1.7.0. See the [foundation evidence](../../archive/pg1-qualification.md). Deployment may use
a local container or an externally managed PostgreSQL service with the same qualified
settings. A second PostgreSQL major or connection proxy requires explicit qualification.

## Consequences

A PostgreSQL service becomes a dependency for durable embedded users. There will
be migration downtime, new connection/TLS/role configuration and changes to the
Mnesia-specific host transaction helper APIs. Preserve public workflow, query and
dashboard behavior; document storage/helper changes explicitly.

PostgreSQL supplies different isolation and durability mechanisms. Correct behavior
requires a pinned transaction connection, rollback/retry rules, atomic missing-key
insertion, committed event ordering, safe connection cleanup and explicit handling
of lost commit acknowledgements. The detailed plan makes these release gates.

Supporting one durable backend reduces the long-term implementation and test matrix.
A short transition window is necessary to produce and verify an offline migration;
it is not a promise of continuing Mnesia feature parity after cutover.

This decision does not reopen D6 or implement SaaS, Airlock, automatic HA, RLS-based
customer isolation, a new retention service or arbitrary artifact archival. Those
remain separate scopes. PostgreSQL qualification must complete before claiming any
new storage guarantee.

## Alternatives considered

- **Keep Mnesia indefinitely:** preserves the database-free embedded experience but
  retains the operational/growth work identified in ADR 0007 for a centralized service.
- **Support both durable backends:** increases migrations, concurrency semantics,
  recovery and release qualification work; rejected as the long-term target.
- **Mnesia for execution, PostgreSQL for history:** adds another delivery, freshness
  and reconciliation boundary; unnecessary for this transition.

## References reviewed 2026-09-22

- [epgsql](https://github.com/epgsql/epgsql): native Erlang driver, parameterized queries and TLS options.
- [PostgreSQL isolation](https://www.postgresql.org/docs/current/transaction-iso.html).
- [PostgreSQL locking](https://www.postgresql.org/docs/current/explicit-locking.html).
- [Commit durability](https://www.postgresql.org/docs/current/wal-async-commit.html).
- [JSON storage semantics](https://www.postgresql.org/docs/current/datatype-json.html).

These establish database/driver behavior, not qualified Loom performance or recovery.
