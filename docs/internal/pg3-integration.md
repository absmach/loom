# PG-3: initial engine and SDK integration

**Status:** initial integration implemented and database-qualified; **PG-3 is not
complete**. Scoped attempt/task reads and paged startup recovery now extend the
initial integration; see the [operational query audit](pg3-query-audit.md).
The [accounting slice](pg3-accounting.md) adds exact SQL totals, receipt indexes
and paged ledger reads. The [pending-work slice](pg3-pending-work.md) adds indexed
retry discovery and paged interrupted checks. The [authorization slice](pg3-authorization.md)
moves final command policy checks outside PostgreSQL retry loops.
[Cold workflow recovery](pg3-fresh-vm.md) now qualifies the existing-atom vocabulary
and same-version restart in a new VM. [Outage and uncertain-reply checks](pg3-outages.md)
cover lost database connections and committed commands whose process reply is lost.
[Payload boundary checks](pg3-payloads.md) fix private depth/node mismatches for
accepted messages and full activity windows. Remaining work includes complete native parity
and the remaining failure/recovery audit in the
[accepted transition plan](design/postgresql-transition.md). D1–D6 stay closed.

## Implemented

- Native instances accept `storage => {postgres, Pool}`; Elixir accepts
  `storage: {:postgres, pool}`. `Loom.Postgres` exposes explicit migrations, grants,
  pool creation and pool shutdown. Hosts own the pool lifetime and use separate
  migration/runtime credentials. Startup does not run migrations or select a
  database implicitly. The Mnesia default remains until the scheduled cutover.
- A significant instance child monitors the dedicated PostgreSQL owner. Session
  loss or owner-process death shuts down the whole instance, including local
  workers, jobs, capacity and recovery services. Normal one-for-all service
  recovery reinstalls that monitor. The public PostgreSQL child specification is
  **temporary**, so host supervision does not automatically reacquire ownership,
  even after an abnormal instance exit. An operator explicitly starts it again.
- Dispatch checks ownership after authorization, immediately before execute,
  remote submit, inspect or cancellation callbacks. Mutations retain epoch/session
  checks inside their transaction. An external effect already sent remains
  uncertain; this does not replace receiver-side fencing or stop remote work.
- Native public Control and Query boundaries convert operational database and
  stopped-instance failures into `unavailable`. Direct COMMIT ambiguity and Control API process exits/timeouts additionally
  report `durability: unknown`. Database-only misuse and programmer errors still
  raise; no boundary automatically replays a command. A process exit/timeout can
  also hide a committed write, so hosts must preserve the exact command identity
  and inspect/replay its existing receipt after recovery.
- Writers take a separate session advisory lock **before** their SERIALIZABLE
  snapshot. The persisted per-instance lock identity prevents cross-instance key
  collisions. This avoids repeated stale snapshots among ordinary queued engine
  writers; the existing three-attempt confirmed-rollback retry bound remains.
  Checkout, lock, statement and transaction bounds still apply. Owner fencing and
  the instance row lock remain mandatory; writer admission grants no authority.
  Unlock and pool reset release the lock; borrower death kills its connection.
  Read-only snapshots remain concurrent with writers. This is not a throughput
  qualification or an active-active scheduling design.
- Additive SQL schema **3** removes the incorrect unique constraint on
  `(instance_id, workflow_id, sequence)`. Operational events use instance event
  IDs while workflow events carry workflow revisions; those numbers can overlap.
  Native event identity remains `(instance_id, event_id)`. A workflow/event-ID
  index supports retained event traversal. Existing payloads, event IDs, revisions
  and the checksummed schema-1/schema-2 files are unchanged.

See [SDK configuration](../../packages/loom_elixir/README.md) and the
[database fixture/profile](../../examples/postgres/README.md) for setup.

## Reproduce

With the pinned local PostgreSQL fixture prerequisites plus Elixir/Mix:

```sh
python3 scripts/check_postgres_engine.py --output /tmp/loom-pg3-check
```

Use a fresh output directory. The runner creates and removes only its own uniquely
named disposable Compose project, databases, TLS files and lost-COMMIT proxy. It
records sanitized logs, a source fingerprint and a JSON result. It makes no LLM
calls and never contacts, migrates or seeds the live dashboard.

The runner first executes all PG-1 and PG-2 cases, including real serialization,
deadlock, lost COMMIT reply, owner fencing across VMs and schema upgrades. Added
concurrency coverage queues twelve writes and verifies each callback executes
once without consuming serialization retries during ordinary contention.

Native engine scenarios then prove:

1. Draft/review/gate execution reaches approval, accepts an authorized decision,
   completes, and retains events and idempotent submission across explicit restart.
2. Killing the owner connection or process stops a running worker and its entire
   instance. The host does not restart it automatically; stale writes fail. Explicit
   restart advances the epoch and suspends interrupted work without redispatch.
3. Ownership lost inside an authorization callback prevents subsequent execution.
4. A normal capacity-service crash/restart preserves the owner guard, which still
   shuts the instance down when the ownership session is subsequently lost.
5. Invalid configuration, stopped public reads, operational errors and explicit
   COMMIT ambiguity have their documented boundary behavior; programmer exceptions
   are not hidden.

The [native parity harness](pg3-query-audit.md#native-parity-harness) also runs
seven existing workflow/control modules with explicit ETS instance fixtures
redirected to PostgreSQL. Its qualification and remaining query work are recorded
in the [query audit](pg3-query-audit.md#database-qualification).

The SDK suite uses PostgreSQL for its shared workflow fixture and unique instance
IDs per test. Its explicit ETS lifecycle fixtures and Mnesia-specific helper tests
retain their original backends. **Passing all 39 tests is initial SDK evidence,
not a claim that every native test or host helper has migrated.** PostgreSQL tests
allow a bounded two-second mailbox wait instead of the default 100 ms memory-store
wait; this is not a performance target. Existing assertion semantics remain intact.

## Evidence

The initial engine/SDK integration run (before scoped-read work) passed:

- `/tmp/loom-pg3-final/report.json` — foundation, transactional store, engine and
  SDK stages; four foundation tests, three store tests, two engine tests containing
  the scenarios above, and 39 SDK tests. Exactly one lost COMMIT reply observed.
- Source SHA-256:
  `618572f67357c0942e520408eb7a53541678cbb5f5d1b120871e4d04165b6d95`.
- Base revision: `3afb239`; these changes follow the committed PG-2 implementation.
- `/tmp/loom-pg3-integration-1` retains the initial event-sequence conflict failure.
  `/tmp/loom-pg3-integration-2` retains the default 100 ms SDK wait failure and
  serialization exhaustion. Those findings led to schema 3, bounded database
  waits, and writer admission before snapshot creation. They are not hidden or
  counted as passing qualification.

The identical source passed all **29** existing release stages in
`/tmp/loom-pg3-release/report.json`: 571 suite tests, two fresh consumer tests,
recovery/restore, packages/releases and browser validation (99.99 seconds).
`/tmp/loom-pg3-results.json` joins the two reports. Counts and reproduction are
summarized in [validation history](validation.md). The release regression runs
the established Mnesia/ETS profile and packaging/browser checks, not a PostgreSQL
dashboard or live-data cutover.

## Remaining PG-3 scope

- Complete the remaining native parity/failure matrix, including retained payload
  maxima and remaining operational error paths. [Single-message and activity-window
  bounds](pg3-payloads.md) are covered; accumulated task histories can still exceed
  the row limit and must be resolved. Connection outage and process-level
  COMMIT recovery are covered by the [fault checks](pg3-outages.md). Cold workflow recovery
  is separately qualified in the [fresh-VM stage](pg3-fresh-vm.md). The seven-module parity harness
  now covers ordinary workflow/budget/capacity/retry/repair/schedule/report cases;
  its explicit Mnesia crash/import fixtures do not count as PostgreSQL evidence.
- Finish the remaining query/payload and failure matrix from the
  [operational query audit](pg3-query-audit.md). The identified whole-instance
  payload scans are replaced by scoped reads, SQL aggregates and indexed/paged
  discovery; this is not yet the retained-history performance qualification.
- Audit all store transactions and error paths, including callbacks outside
  retryable transactions. Authorization retry safety, the cold-start native atom
  vocabulary, connection outages and process-level COMMIT uncertainty now have
  dedicated regression coverage.
- Finish parity and failure evidence on one unchanged candidate before closing
  PG-3 or advancing to PG-4 host effects/outbox migration.

The live dashboard is intentionally unchanged. No Mnesia export/import, real-data
migration, automatic failover, SaaS transport or new dashboard feature is included.
