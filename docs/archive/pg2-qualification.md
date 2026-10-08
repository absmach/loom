# PG-2 — Transactional PostgreSQL store and ownership

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../README.md) and
> [current status and roadmap](../internal/roadmap.md). Original evidence and limits remain below.

**Date:** 2026-09-22. **Status:** store/ownership implementation and real-database
qualification complete. Engine/SDK configuration and full workflow parity are PG-3.
This phase does not enable PostgreSQL in the live dashboard, migrate existing runs,
replace host effects/outbox helpers, or add automatic failover.

## Reproduce

From the repository root, with the [PG-1 prerequisites](../../examples/postgres/README.md):

```sh
python3 scripts/check_postgres_store.py --output /tmp/loom-pg2-check
```

Use a new output directory. The runner creates its own Docker project, random
passwords, loopback ports, TLS material and PostgreSQL databases. It runs PG-1
checks, then creates a separate `loom_pg2` database for the store suite. It also
starts independent BEAM VMs and a local PostgreSQL protocol proxy for the lost-reply
case. The proxy logs no protocol payloads or credentials. Container/database/proxy
cleanup runs on completion or failure. No existing preview or provider is contacted.

For the current deployment/package/browser regression gates:

```sh
CHROMIUM_PATH=/path/to/installed/chrome \
python3 scripts/check_d3_release.py --output /tmp/loom-pg2-release-check
```

Omit `CHROMIUM_PATH` when Playwright's expected browser is installed. Ordinary
`rebar3 eunit` runs the shared ETS/Mnesia conformance cases but skips real PostgreSQL
cases unless invoked through the disposable runner; it is not a substitute for that
runner. The real-database suite runs seven EUnit cases across two modules, containing
the scenarios below, and requires exactly one observed dropped commit reply.

## Evidence

Base revision: `79dfe6ff9910a52e256dd5ba01bb5070699f1975` plus PG-2 changes.
Source fingerprint:
`88a8aaf22526e3a2b11ac4e738232540f9cfdc78c23af7f6faee2e7c5877a223`.
The runner checks that sources remain unchanged throughout qualification.

- PostgreSQL evidence: `/tmp/loom-pg2-final/report.json` and adjacent logs.
- Store scenario: passed in 27.062 seconds; `lost_commit_replies: 1`.
- Existing deployment regression: `/tmp/loom-pg2-release/report.json` — all **29**
  stages passed, including **570** suite tests, two fresh-consumer tests, native
  compilation/Xref, recovery/restore, packages/releases and browser validation.

The pinned database/driver/pool/toolchain and host profile are unchanged from
[PG-1](pg1-qualification.md). The Docker database is tmpfs-backed. These tests
establish transaction, concurrency and process-loss behavior; they do not establish
persistent-media crash durability, backup recovery time or production capacity.

| Scenario | Result checked |
| --- | --- |
| Shared contract | The same fixture runs on ETS, Mnesia and PostgreSQL: CRUD, rollback, nested reads, event selection, creation/finish ordering, unknown finish times, bounded cohort overflow and attempt lookup. Backend-specific exception wrappers are not required to be identical. |
| Typed families | All eleven ordinary record families plus events round-trip through their individual tables; control/schedule compound identities, reports and binary/NUL scope values survive unchanged. |
| Upgrade | Populate schema 1, reject it at current runtime startup, migrate to schema 2 without losing the sentinel payload; reject an attempted downgrade. PG-1 concurrent migration/checksum/drift/TLS tests still pass. |
| Conditional writes | Two contenders observe an absent workflow; exactly one conditional commit succeeds. A failed condition leaves the winning record unchanged. |
| Snapshot | A writer commits while a read-only snapshot remains open; that reader retains its original view. Read-only mutation and incompatible nested handles are rejected. A child process cannot use its parent's pinned transaction context. |
| Counters | Rolled-back allocations are rolled back; imported explicit execution/event IDs raise the floor. A later allocator cannot publish a cursor ahead of an earlier uncommitted event. |
| Retries | A real concurrent update produces a serialization retry; a real two-session cycle produces a deadlock victim. Deterministic SQLSTATE probes verify retry classification and exhaustion after three attempts. |
| Connection lifecycle | Killing a transaction borrower leaves no staged project. Connections remain usable afterward. A failure strictly after a received COMMIT acknowledgement cannot retract that known success. |
| Ownership | Same-instance startup is rejected while another owner lives; other instances coexist. Backend loss invalidates the owner. An importing instance cannot acquire ownership. |
| Persisted fencing | A suspended old owner still looks locally alive, but its stale epoch cannot write after replacement. Epoch advancement waits for old in-flight writes to settle; those writes roll back when the old ownership session has disappeared. |
| Independent VMs | A second BEAM is rejected for the same instance. Terminating its ownership backend permits replacement with a higher epoch and rejects its stale writes. SIGKILL of a separate owning BEAM releases ownership and permits recovery. |
| Lost commit reply | The proxy sees PostgreSQL's COMMIT completion and drops the reply. The caller receives `commit_unknown`, executes its callback once, and subsequently reads the committed receipt by its stable identity. |
| Index eligibility | `EXPLAIN (ANALYZE, BUFFERS)` exercises creation-cohort and attempt indexes on a small fixture, with sequential scans disabled. This verifies available indexed access paths, not production plan selection or load performance. |

Expected driver/owner crash reports from failure injection remain in the logs.
Use the assertions and final report, not the absence of error-shaped log messages,
to determine the result.

## Implementation contract

`loom_store_pg:open(InstanceId, Pool)` is the native internal entry point, after
explicit administrative migration and `loom_pg_pool:start/2`. The returned handle
works through the existing `loom_store` data/transaction facade. The engine's
`storage` option does **not** accept PostgreSQL yet. The old unscoped PostgreSQL
callbacks fail with `explicit_instance_required`; they cannot guess a database or
fall back to volatile storage.

Schema 2 is additive. The checksummed schema-1 migration remains unchanged. The
new migration introduces an instance lock identity/backend PID, completes typed
projection indexes, and keeps absent legacy projection fields null. IDs, scopes,
names and payloads remain lossless bytes; missing timestamps are not converted to
zero. The codec does not create atoms: a host must load its own record/enum vocabulary
before reading it in a fresh VM, as the remote fixture explicitly does.

`migrate(Config)` advances to the latest known schema. Administrative
`migrate(Config, Target)` can initialize/advance to a known target for staged upgrade
qualification; it cannot downgrade a newer database. Runtime startup always checks
the latest required schema. Apply migrations in a maintenance window with owners
stopped. Reapply explicit runtime grants after a migration adds objects.

### Transactions and failure handling

- One borrowed connection is pinned in the calling process. Compatible nested
  operations join it; another instance/pool handle is rejected. The private SQL
  helper requires that process's active context. A read-only outer callback cannot
  be upgraded to a writer.
- Writes use `SERIALIZABLE`. An instance row lock serializes its mutations and
  coordinates them with epoch advancement. This deliberately favors correctness
  and matches the initial single-owner profile; it is not a concurrent-writer
  throughput claim. Different instances lock different rows.
- Reads use `REPEATABLE READ READ ONLY`. The pinned connection supplies a coherent
  multi-statement snapshot while other writers can commit. Native indexed queries
  filter scope/time/ownership before applying `LIMIT + 1`; overflow is explicit.
- Only confirmed serialization/deadlock aborts are retried, after acknowledged
  rollback, at most three attempts within the configured transaction time budget.
  A caller's ordinary exception is rolled back and re-raised. Callback-returned
  values retain existing store semantics; returning an error-shaped value does
  not itself request rollback.
- Callbacks must contain **database-only** operations. Do not put authorization,
  notifications, dispatch, model calls, shell commands or other external actions
  inside them. The store never dispatches an effect. Results leave the outer write
  transaction only after COMMIT is acknowledged; nested results are provisional
  until that outer boundary succeeds. `sync` inside a transaction is rejected.
- A connection failure during COMMIT produces `error({postgres, commit_unknown})`.
  It discards the connection and never replays the callback automatically. Reconcile
  via the original command/receipt identity. A later pool-reset failure preserves
  an already acknowledged result instead of pretending that commit failed.
- Checkout, statement, lock, idle-transaction and transaction deadlines remain
  bounded by configuration. Retries share one elapsed-time budget. The connection
  lease has a one-second cleanup margin. Arbitrary non-database work in a callback
  cannot be forcibly interrupted by the transaction helper.

Within an instance, the row for that instance is always locked before record,
constraint or counter writes. Counter rows share the transaction, rather than using
PostgreSQL sequences for event IDs. Imported explicit event/execution IDs can raise
that floor without changing stored identities. The generated SQL identity introduced
for advisory-lock keys is **only** a lock identifier, not an event sequence.

### Ownership and lifecycle

Each instance has a dedicated PostgreSQL session with a session advisory lock in
the reserved two-integer namespace `2147483101`. Its second key is the persisted
unique positive instance lock identity, avoiding a hash collision between instance
names. The session is separate from the transaction pool and holds its lock while
idle. Successful ownership acquisition increments the persisted epoch under the
same instance row lock used by writers.

A store handle captures that epoch, backend PID and local owner process. Transactions
validate the ready state, epoch/backend identity and actual PostgreSQL advisory lock
before their callback and before commit. A former owner cannot write after the next
owner advances the epoch. The row lock also prevents a new epoch from jumping ahead
of a transaction still settling under the old one.

The owner monitors its parent and links its database connection. Connection loss
is fail-stop; a bounded heartbeat also detects a black-holed ownership session.
The parent receives `{loom_pg_owner_lost, OwnerPid}`. There is no automatic leadership
reacquisition. Explicit close/parent death releases the dedicated session. Different
instances may share a finite host-configured transaction pool; pool names must not
be generated dynamically from tenant identifiers.

A committed database write is not a continuing permission to dispatch an external
operation. PG-3 must consume owner-loss notification, stop admission/dispatch,
normalize store errors and validate ownership at the engine boundary. Already sent
external work still requires receiver fencing/receipts; those host helpers are PG-4.
PostgreSQL locks do not undo shell commands or HTTP requests already sent.

## Remaining work and references

PG-3 wires engine/SDK configuration and qualifies all workflow, budget, report,
capacity, schedule and query paths. Generic internal `list/2` and complete per-run
event reads retain their existing semantics; replacing unbounded operational scans
and checking maximum accepted payloads belongs to that parity work. PG-4 replaces
host effect/outbox persistence, then PG-5 migration, PG-6 full PostgreSQL release/load/
restore qualification, PG-7 cutover and PG-8 Mnesia removal close the agreed track.
The live preview and its paused schedules remain unchanged.

The transaction/locking choices use PostgreSQL 18's documented
[isolation semantics](https://www.postgresql.org/docs/18/transaction-iso.html) and
[explicit/session advisory locks](https://www.postgresql.org/docs/18/explicit-locking.html),
checked 2026-09-22. The Loom-specific guarantees above are supported by the test
fixtures; PostgreSQL's facilities alone do not establish application correctness.
