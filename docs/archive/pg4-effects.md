# PG-4: PostgreSQL host effect receipts

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../README.md) and
> [current status and roadmap](../internal/roadmap.md). Original evidence and limits remain below.

**Status:** first PG-4 slice implemented; subsequent [embedded host qualification](pg4-embedded-host.md)
completes PG-4. This slice adds the
PostgreSQL receipt/fence helper and explicit host SQL context. It does not migrate
the live preview or either example host. PostgreSQL outbox claims are implemented
in the subsequent [outbox slice](pg4-outbox.md). D1–D6 remain closed.

The subsequent [receiver identity slice](pg4-receiver-identity.md) adds schema 8
and pinned receiver handles. Current runtime startup requires that explicit upgrade.

## Contract

`loom_effects_pg:open(Pool, Namespace, Limit)` uses the existing schema-7
`loom.effect_namespaces` and `loom.effects` tables. No schema migration is added.
The pool is explicitly migrated and granted runtime access before use. A receiver
can own its database independently of the workflow engine; opening effects does
not acquire or require a workflow instance owner. Host business tables live
outside Loom's private schema and are created/granted by the host's migrations.

Namespaces are stable binary identifiers of 1–256 bytes, with a fixed capacity
of 1–1,000,000 receipts. Reopening with a different limit fails. Receipts and
cancellation tombstones count toward capacity forever; settlement does not free
space and the helper never evicts evidence. The operation key includes instance,
full scope and operation identity, while the binding digest fixes the original
attempt, generation, input and operation settings, including its deadline.

Acceptance, completion, cancellation, pre-delivery fencing and inspection use a
namespace row lock. This deliberately serializes the bounded namespace, including
admission races. PostgreSQL READ COMMITTED sees the preceding lock holder's
committed result. No throughput/HA claim is made by this slice.

`complete` passes an opaque transaction context to a one-argument callback. Use
only `Loom.Effects.query(tx, sql, params)` for transactional business writes. It
runs a single parameterized statement on the receipt's pinned connection, accepts
SELECT/INSERT/UPDATE/DELETE/WITH, and rejects transaction/session control statements.
It is a trusted host API, not a sandbox for hostile SQL or database functions.
Do not obtain another pool connection, call a driver directly, change transaction
settings, or perform network, filesystem, process or object-storage effects in
that callback. Such actions cannot join the receipt's transaction.

Contexts cannot be used from another process, after return, or during a later
callback. SQL/query failures poison the transaction even when caught. Callback
exceptions, invalid/oversized output and expiration before or after the callback
roll back both the business write and receipt. Host callbacks are never retried
automatically. Nested PostgreSQL host/workflow helper transactions are rejected;
the API does not join an arbitrary application transaction.

Cancellation and completion take the same lock. The first terminal outcome wins;
subsequent calls return its exact receipt without invoking a callback. `cancel`
requires prior acceptance; `fence` can persist a tombstone before delivery and
after deadline expiry, subject to capacity. Missing evidence and any error prove
neither cancellation nor successful completion. Receipt strings grant no authority:
the host must verify the complete bound result via inspection.

A COMMIT failure returns `durability_unknown`, discards the connection and never
replays the callback. Inspect the original operation identity before deciding
what to do. A killed borrower loses its connection and uncommitted work rolls back.
This does not extend database guarantees to external effects or restore externally
stored artifact bytes.

## SDK migration example

```elixir
# pool was explicitly started with Loom.Postgres.start_pool/2, after migration.
# public.orders is owned and migrated by the host, with runtime grants.
{:ok, effects} = Loom.Effects.open({:postgres, pool, "orders-v1"}, 4096)
{:ok, _accepted} = Loom.Effects.accept(effects, envelope)

Loom.Effects.complete(effects, envelope, fn tx ->
  {:ok, 1} = Loom.Effects.query(tx,
    "UPDATE public.orders SET published = true WHERE id = $1", [order_id])
  %{"published" => true}
end)
```

The former `open(:table, limit)` and zero-argument Mnesia callback remain only for
the staged migration. Existing deployments are not silently switched. The subsequent [outbox slice](pg4-outbox.md) adds PostgreSQL sender claims; this example makes
no atomic-enqueue promise for an arbitrary application transaction.

## How to test

From the repository root, with Docker and the existing build dependencies:

```sh
ERL_FLAGS='+S 4:4' python3 scripts/check_postgres_effects.py \
  --output /tmp/loom-pg4-effects-check
```

Choose a new output directory each time. The script creates a unique disposable
PostgreSQL 18.6 Compose project, random credentials and receiver database, runs
foundation/store checks plus the Erlang effects tests and full SDK suite, and removes its containers
and volumes. It never contacts a model provider or modifies the preview.

Coverage includes atomic business-write/receipt commit, duplicate delivery,
rollback on exceptions/invalid output/SQL failure/deadlines, rescued query failures,
escaped and cross-process contexts, cross-helper nesting, bindings/scoped identity,
capacity races, cancellation/completion races, pre-delivery and expired fences,
borrower death, pool reopen, and a proxy-dropped *confirmed* COMMIT reply. The proxy
must observe exactly one lost reply; the callback count must remain one and both
the business row and completed receipt must be readable afterward.

This slice does not close the PG-4 acceptance gate. The subsequent [outbox slice](pg4-outbox.md) covers PostgreSQL claims/epochs,
attempt bounds and recovery with separate sender/receiver databases. Receiver identity is covered by the [schema-8 slice](pg4-receiver-identity.md). The subsequent [remote](pg4-remote-host.md) and
[dashboard](pg4-dashboard-host.md) integrations qualify their SQL business tables
and recovery. The [embedded example and its consumers](pg4-embedded-host.md) now complete PG-4. Offline import
is PG-5; complete PostgreSQL release/restore/performance qualification is PG-6.

## Retained qualification evidence

`/tmp/loom-pg4-effects-final/report.json` passed on 2026-09-24 against source
`8ae00c7883714a652b0bd5073002c0ffee92f00dbaebc582221bb0567cd90a46`.
The report records the source digest, step logs and cleanup; it observed one dropped
store COMMIT reply and one dropped effect COMMIT reply. The first development run
(`/tmp/loom-pg4-effects-1`) also passed before the additional context/race checks.
Existing Mnesia effect, remote effect and API boundary regression tests passed
separately (10 tests). No full PG-4 or PostgreSQL release qualification is claimed.
