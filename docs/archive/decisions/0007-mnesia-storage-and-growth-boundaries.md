# ADR 0007 — Keep Mnesia with explicit storage and growth boundaries

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

**Status:** Superseded as the target architecture by [ADR 0011](../../internal/decisions/0011-postgresql-single-durable-store.md).
Mnesia remains the implemented, qualified store until that transition passes its cutover gates.
**Date:** 2026-09-19
**Related:** [ADR 0004](../../internal/decisions/0004-embedded-engine-and-public-interfaces.md),
[D3 recovery qualification](../d3-qualification.md),
[D4 workload qualification](../d4-qualification.md)

## Context

Loom embeds an Erlang/OTP engine in its host product. Mnesia provides transactional
workflow persistence inside that runtime without a separate database service.
The choice applies to the shared engine across products; product business data
remains in the product's own persistence layer.

Oban and Hatchet demonstrate advantages of SQL-backed orchestration. Oban documents
atomic job enqueueing alongside application database changes and shared backups.
Hatchet describes PostgreSQL as the durability layer for both its task runtime
and observability system. Those benefits are relevant design inputs, rather than
evidence that workflow complexity itself requires PostgreSQL.

## Decision

Keep Mnesia as Loom's authoritative durable workflow store. Continue implementing
bulk operations and scheduling against the existing transactional contracts.
ETS remains an ephemeral development/test option. This decision does not start a
PostgreSQL backend, Ecto integration or cross-backend compatibility project.

Mnesia can support the planned workflow semantics, but database capability alone
does not qualify their implementation, capacity or failure guarantees. Preserve
the public SDK and store boundary so future changes can be evaluated without
making clients depend on private tables. An alternative backend would still need
explicit migration and correctness qualification; it is not a configuration swap.

## Tradeoffs and current limits

| Concern | Current Mnesia choice | PostgreSQL advantage to consider |
| --- | --- | --- |
| Deployment | Embedded in the BEAM; no separate database service required | Reuses database infrastructure where the host already operates PostgreSQL |
| Workflow state | Transactions commit state, events, intents and receipts together | SQL transactions can support the same class of state guarantees |
| Queries | Loom maintains purpose-built indexes and bounded projections | SQL query planning, varied indexes and partitioning support richer historical queries |
| Read/write contention | Coherent snapshots hold locks; bulk reads share physical tables across instances | MVCC lets ordinary reads and writes proceed without blocking each other; explicit locks still matter |
| Retention | Current `disc_copies` tables reside in both RAM and on disk | Disk-backed storage is better suited to history much larger than available RAM |
| Operations | Loom qualifies its own recovery and restore procedures | Established backup, WAL archival and point-in-time recovery facilities |

Loom currently qualifies one active owner per instance on a single local Mnesia
node. Mnesia offers replication, majority checks and fragmentation, but Loom has
not qualified distributed ownership, automatic failover or network-partition
behavior. Choosing PostgreSQL would not by itself solve workflow ownership,
external-effect fencing or exactly-once effects either.

D4 measured 1,000 retained primary runs with eight browser viewers, four SDK
readers and four local workers, including 80 workflows offered at four per second.
That is a measured workload, not a maximum capacity, a production SLO or evidence
for millions of retained runs. See the linked qualification for payload, graph,
policy and duration limits.

Durable history and terminal workflow runtime structures still grow with retained
runs. Hibernation releases transient process heaps; it does not archive history
or retire terminal supervisors. Event-window pruning does not expire command
receipts, original accounting evidence or complete workflow payloads. Mnesia's
disk-only copies and fragmentation are options requiring separate design and
measurement, not automatic remedies for these growth limits.

## Host database transaction boundary

A PostgreSQL business-data commit and a Loom Mnesia workflow commit are separate
transactions. For example, saving an order and submitting its workflow through
the SDK does not make both writes atomic.

An integration requiring reliable delivery must use a durable host outbox or an
equivalent explicit protocol: commit the business change and delivery intent in
the host database, retry delivery with a stable idempotency identity, and reconcile
acknowledgements. Effect receipts must commit with the effects they attest to.
This describes the required boundary; Loom's existing Mnesia sender outbox is not
an implemented PostgreSQL transaction bridge.

## Follow-up work and reconsideration triggers

Track these as separate storage/operations work, preserving D3/D4's documented
completion scope and the next D5 bulk-operation checkpoint:

1. Define bounded retention and archival for complete runs, payloads and terminal
   runtime structures. Specify what remains available for audit, command replay,
   accounting and restore before deleting evidence.
2. Measure larger retained histories and longer-running workloads with realistic
   graphs, payloads, authorization and budget contention. Include startup/recovery
   time, memory, storage growth and query/write interference.
3. Define and qualify ownership, fencing, recovery objectives, failover and
   partition behavior before promising highly available deployments.

Reopen the storage decision if required retention no longer fits the memory or
recovery budget; concurrent historical queries prevent meeting measured latency
targets; customers require SQL reporting or shared-database atomic enqueueing; or
availability/operational requirements impose excessive custom infrastructure.
A centralized service with millions of retained runs and extensive historical
analysis would warrant that review before further Mnesia-specific expansion.

Evaluate PostgreSQL as an authoritative backend and a separate historical store
as distinct alternatives. An exported historical projection could retain Mnesia
for live execution, but would need durable export/replay, explicit freshness and
authorization, and reconciliation. Neither alternative is currently implemented
or accepted as a dependency. Record a successor ADR if the chosen architecture
changes; do not treat the current choice as a permanent technology constraint.

## References reviewed on 2026-09-19

- [Oban: transactional control and database backups](https://oban.hexdocs.pm/Oban.html).
  Core Oban also documents MySQL and SQLite engines; this decision makes no claim
  that every Pro feature has identical backend support.
- [Hatchet: runtime and observability durability](https://github.com/hatchet-dev/hatchet/blob/main/README.md).
- [Mnesia: storage modes, transactions and majority checks](https://www.erlang.org/doc/apps/mnesia/mnesia.html).
- [PostgreSQL MVCC](https://www.postgresql.org/docs/current/mvcc-intro.html),
  [indexes](https://www.postgresql.org/docs/current/indexes-types.html),
  [partitioning](https://www.postgresql.org/docs/current/ddl-partitioning.html) and
  [backup/recovery](https://www.postgresql.org/docs/current/backup.html).

These references establish documented capabilities, not comparative benchmarks.
