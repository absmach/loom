# PostgreSQL transition plan

**Status:** PG-1 through PG-5 are complete for their accepted phase profiles.
PG-5 closes under the user's 2026-09-24 decision to discard legacy test data and
start with a fresh PostgreSQL database. The
[consolidated PG-3 acceptance record](../pg3-qualification.md) covers engine/SDK
parity, accumulated payload storage, the transaction/error audit and failure/restart
checks. Schema 7 preserves full task histories, command receipts and combined
attempt evidence in bounded physical rows. Schema 8 adds durable receiver identity.
See [PG-3 integration](../pg3-integration.md).

**PG-4: host effects/outbox helpers and examples is complete.** The
[host effect receipt slice](../pg4-effects.md) adds PostgreSQL receipts, cancellation
fences and an explicit SQL callback context. The [outbox slice](../pg4-outbox.md)
adds durable claims, bounded attempts and separate-database recovery.
[Receiver identity](../pg4-receiver-identity.md) and the
[remote host migration](../pg4-remote-host.md) are implemented. The
[dashboard host](../pg4-dashboard-host.md) and
[embedded host/package consumers](../pg4-embedded-host.md) have qualified PostgreSQL
profiles. **PG-5 offline migration and rehearsal is complete for the revised scope.** The
[pinned exporter and bundle verifier](../pg5-offline-export.md) and
[resumable archive staging](../pg5-archive-staging.md) are implemented, with
[qualified native SQL projection](../pg5-native-projection.md).
[Read-only engine preflight](../pg5-engine-preflight.md) is implemented and
qualified for its inactive diagnostic boundary. The [completion gate](../pg5-migration-rehearsal.md)
now implements reviewed dashboard host migration, authority/signature checks,
public-view comparison, atomic activation and pre-execution abort. Its full fixture
qualification has passed. The user waived transfer of the disposable Mnesia preview
data; its failed historical checkpoint is excluded from the revised exit gate.
**PG-7 fresh-database rollout is complete:** the selected preview on port 4115
uses PostgreSQL, with smoke/browser and restart/replay evidence recorded in the
[rollout checkpoint](../pg7-fresh-rollout.md). PG-6 functional/operating checks
passed; its long workload tiers remain deferred. PG-8 Mnesia removal and final
qualification remain. D1–D6 stay closed.
See [PG-1 evidence and fixed performance gates](../pg1-qualification.md) and
[PG-2 store/ownership evidence](../pg2-qualification.md).
**Date:** 2026-09-24
**Baseline:** `f77fa9e` — D1–D6 complete; 28 qualification stages passed, 565 suite
tests and two independent consumer tests, plus full browser qualification.
**Decision:** [ADR 0011](../decisions/0011-postgresql-single-durable-store.md).

## Outcome and fixed scope

Replace Mnesia with **one supported durable backend: PostgreSQL**, for both embedded
Loom and the future shared service. Preserve workflow behavior, identities, receipts,
usage, approvals, artifacts and the generic dashboard. Remove Mnesia from the shipped
runtime after a verified offline migration path and final qualification exist.

This is a storage transition, with the ownership and host-transaction work needed to
keep existing guarantees. It does not implement SaaS network APIs, Airlock, automatic
failover, active-active scheduling, new dashboard features, a retention/archive
service or per-agent integrations. D6 stays closed. The existing Mnesia preview
contains disposable test data; transferring its records and schedules is outside
the revised rollout scope. Qualification uses deterministic isolated fixtures and
makes no paid model calls.

Pinned PG-1 profile: PostgreSQL 18.6, `epgsql` 4.8.0, `pooler` 1.7.0; a single writable primary; direct connections;
one active engine owner per instance; explicit migrations; an offline maintenance
window for cutover. The [fixture](../../../examples/postgres/README.md) pins the image digest and driver/pool
versions. These are the initial support boundary, not claims about other
majors, PgBouncer, read replicas or multi-region operation.

## Repository inventory and dependencies

| Current area | Required transition |
| --- | --- |
| `apps/loom_store/src/loom_store.erl`, `loom_store_backend.erl`, `loom_store_mnesia.erl`, store supervision and app metadata | Complete the instance-scoped storage contract, add PostgreSQL lifecycle/transactions/queries, then remove Mnesia dispatch/dependency. PG-2 implements the scoped SQL store and native ownership lifecycle; engine option wiring remains PG-3. |
| `apps/loom_store/include/loom_store.hrl`, workflow/execution/finish index modules | Map every generic record and indexed query to a versioned schema. SQL indexes replace Mnesia readiness/index tables without changing query membership/order. |
| `apps/loom_core/src/loom_instance.erl`, recovery, scheduler, workflow/capacity/schedule/report command paths | PostgreSQL configuration, cross-process single ownership, transaction/error propagation, startup recovery and unavailable-store behavior. |
| `apps/loom_core/src/loom_effects_mnesia.erl`, `loom_outbox_mnesia.erl`; SDK `Loom.Effects`, `Loom.Outbox` | Replace direct Mnesia receipts, cancellation fences, bounded counts and dispatch claims. Give host effect callbacks the exact SQL transaction context. |
| `loom_import.erl`, `loom_store_import.erl`, SDK import facade | Separate the pinned legacy export tool from the new PostgreSQL importer. Existing standalone-to-scoped import is not a PostgreSQL migration. Preserve previous import receipts/provenance. |
| Dashboard host `effect_receipts.ex`; remote host `receiver.ex`, startup and receiver identity | Migrate fixture business rows and receipts together, preserve receiver incarnation/signing material, and qualify the separate remote database boundary. |
| Embedded/dashboard/remote examples, Loom Code configuration, Mix/rebar applications and releases | Replace local Mnesia directories/node identity configuration with explicit database/pool settings, migrate commands and readiness checks. |
| Native/SDK/Code/dashboard tests; `scripts/check_*`, multi-VM fixtures and release runner | Real isolated PostgreSQL tests and failure injection, migration rehearsal, package/release/browser tests, and revised resource measurements. |
| Architecture, user guides, ADRs and runbooks | Explain the external database requirement, helper API changes, supported settings, migration/rollback and final removal of Mnesia support. |

Audit default/legacy store calls and every use of `list/2`/`list_by/3`, not just modules
named Mnesia. Runtime ETS registries/metrics remain valid in-memory state. They must
not become a substitute durable store or a cache that acknowledges uncommitted state.

## Target storage design

Keep engine records internal. PostgreSQL stores typed identity, ownership, revision,
status and scheduling columns, with versioned payload encoding for bounded nested
state. Avoid a single opaque Erlang-blob table as the final implementation: the
existing dashboard cohorts, budgets, schedules and receipts need indexed SQL access.
The engine still accesses storage through its internal facade; products use the SDK.

Physical groups initialized in migration 0001; record mapping and query plans are
qualified with the actual store in PG-2/PG-3:

| Group | Required contents and constraints |
| --- | --- |
| Migration metadata, instances and owner epochs | Migration checksum/version, instance identity, activation state and fencing generation. Ownership is separate from customer authorization. |
| Workflows and tasks | Original IDs, complete trusted scope, definitions/policies and revisions; composite ownership keys and dependency data. Index creation/finish cohorts and stable tie-break IDs. |
| Attempts and accounting | Exact workflow/task/attempt ownership, outcomes, intent/result/budget/capacity evidence, costs and corrections. Preserve every retained attempt, not just the five in a UI snapshot. |
| Workflow events and counters | Existing IDs, workflow revisions and retained-history boundaries; indexed keyset reads. Preserve counter floors and committed ordering. |
| Activity and attempt reports | Rolling entries and capture cursors, original worker measurements, effective host reports and their complete bounded audit/idempotency history. Preserve the distinction between pruning events and losing reports. |
| Commands and durable controls | Submission/recovery/bulk receipts, per-target outcomes, worker/admission/budget settings and administration receipts. Keys include instance, scope, actor where applicable, and command identity. |
| Schedules | Templates, policy/context, revisions, next due times, paused state, occurrence intents and receipts. Unique occurrence identity prevents duplicate admission. |
| Notifications | Existing delivery state and identities, without assuming exactly-once external notification delivery. |
| Host effects and outbox namespaces | Receiver identity, effect receipts/fences, sender claims, attempt counters and durable limits. Host business tables remain outside the private workflow schema. |
| Migration inventory | Source digest, schema/codec versions, chunk manifests, counts and activation receipt. A partially imported instance cannot start. |

Design constraints:

- Scope every operational query and uniqueness key explicitly. Use fixed schema names
  and parameterized values; tenant input cannot choose SQL identifiers or credentials.
  Use separate migration and runtime roles. Runtime roles cannot create/drop schema.
- Preserve byte-exact identities and digest inputs. Existing Erlang values distinguish
  atom/binary keys, `undefined`, `null` and tuples; JSONB is not a lossless term codec.
  Define versioned codecs and round-trip tests, with no untrusted atom creation,
  executable terms, PIDs or references in durable payloads.
- PostgreSQL JSONB also rejects some valid protocol content, including escaped NUL.
  Use lossless byte storage for canonical opaque payloads/identities where necessary,
  plus validated typed/JSONB projections for SQL queries. Do not silently normalize
  identifiers, re-encode signed material, restrict an existing valid payload or change
  the meaning of a stored digest. Round-trip Unicode, NUL, empty/null and maximum integers.
- All indexed projection columns update in the same transaction as source state.
  Preserve cursor ordering, bound checks, complete totals and authorization filtering;
  SQL LIMIT before per-row authorization can change page semantics and needs explicit tests.
- Use ordinary relational tables/indexes first. Partitioning and automatic expiry are
  future workload decisions; neither may delete receipts or introduce duplicate effects.
- Long database history does not solve terminal supervisor/process growth. Measure
  both. Keep paged recovery/read paths and identify runtime lifecycle work separately
  if it blocks the retained-history targets below.

## Transaction, durability and ownership contract

These rules are prerequisites, not later performance improvements.

1. **One connection per transaction.** A store handle resolves a configured pool; the
   transaction pins one connection to its calling process until commit/rollback.
   Nested store calls join only the compatible transaction. Reject cross-database
   nesting and escaped transaction handles. Do not acknowledge a nested operation as
   durable before its outer transaction commits. Effects helpers retain their explicit
   nested-transaction rejection unless a separately specified API safely changes it.
2. **Coherent reads.** Use `REPEATABLE READ READ ONLY` for multi-query snapshots. Ordinary
   READ COMMITTED is not enough to reproduce a coherent aggregate across statements.
   Read-only callbacks must not write. Reads require no post-read sync operation.
3. **Write isolation.** Start with SERIALIZABLE transactions, explicit consistent row
   locking for state transitions and guarded revision updates. Replay the complete
   database-only callback only after a confirmed serialization/deadlock rollback,
   with bounded attempts and elapsed time. Never retry arbitrary exceptions or external
   callbacks. PG-2 records lock order and reproduces missing-key/concurrent-insert races.
4. **Absence is not a row lock.** `SELECT ... FOR UPDATE` cannot lock a missing record.
   Use unique constraints plus transactional INSERT/ON CONFLICT and identity comparison,
   or a retained parent lock as appropriate. Different content under an existing
   idempotency key must fail, not overwrite. Capacity/reservation checks and writes
   must serialize as a unit, including the first row and concurrent release/correction.
5. **Commit ordering and counters.** Preserve current counter floors and event cursor
   semantics with transactional counter rows/locks initially. Plain PostgreSQL sequences
   are not rollback-transactional and allocation order is not commit order. Never let
   an event with a lower cursor commit after a reader has permanently advanced past it.
   Lock ordering must cover counters, workflows, commands, reservations and schedules.
6. **Durable acknowledgement.** Require `fsync=on`, `full_page_writes=on` and transaction
   `synchronous_commit=on` on the qualified primary. Commit success is the write barrier;
   `sync/1` must not fake durability or emit a second unrelated commit. Publish events,
   admit external execution and acknowledge commands only after successful commit.
   These settings do not promise zero data loss on asynchronous replica promotion.
7. **Unknown commit outcome.** A disconnect/timeout while COMMIT is in flight may mean
   it committed. Return an explicit unavailable/unknown durability outcome and resolve
   through the existing command identity/receipt on reconnect. Do not resend side effects,
   run callbacks again, invent failure, or acknowledge cached state. Audit every facade,
   scheduler, budget, helper and UI error path that currently assumes `sync()` returns `ok`.
8. **Connection cleanup and backpressure.** Bound pool checkout, lock, statement and
   transaction timeouts; roll back/reset or discard a failed connection before reuse.
   A killed owner must not leak a transaction/lock/session tenant context. Reject or
   defer work predictably when the pool/database is unavailable; no fallback to ETS.
9. **One owner across VMs.** Use a dedicated PostgreSQL session ownership lock per
   instance plus a persisted fencing epoch. Lock keys must not silently conflate
   instances. A second live owner fails startup. A new owner increments the epoch;
   every mutating engine transaction validates it so a disconnected former owner
   cannot resume writes. Coordinate epoch advancement with in-flight transactions.
   Loss of the ownership session stops admission and dispatch, invalidates local
   capacity state and suspends/reconciles interrupted work before explicit recovery.
   Initial deployment is fail-stop with explicit restart, not automatic leader election.
10. **External effects remain external.** Old workers can outlive database ownership.
    The epoch must be checked on completion and mapped to receiver-side fences wherever
    the host can enforce them. An already sent HTTP request or shell command cannot be
    undone by a PostgreSQL lock. Keep uncertainty and existing idempotency/receipt rules;
    never claim database failover alone makes external effects exactly once.

Authentication, authorization callbacks, artifact retrieval and remote dispatch stay
outside retryable database callbacks. `SKIP LOCKED`, if later used for outbox claim
selection, is not a coherent dashboard snapshot or a replacement for idempotency.
Direct connections are the initial profile; the dedicated ownership session makes
transaction-pooling proxies an explicit compatibility question.

## Delivery sequence and acceptance gates

Each phase produces a reviewable implementation and test record. Keep runtime changes
in this order; no new unrelated features or providers are prerequisites. Temporary
Mnesia compatibility ends at PG-8, not at an unspecified future date.

| Phase | Deliverable | Exit gate |
| --- | --- | --- |
| **PG-1 — SQL foundation and contracts (complete)** | Pin PostgreSQL/driver/pool versions; local disposable DB/CI setup; complete scoped store behavior; SQL migrations, codecs, schema/index specification and secure configuration. | Empty database migrates and reopens; repeat/concurrent migration is safe; incompatible schema fails; core stays Erlang-only; codec and connection lifecycle probes pass. |
| **PG-2 — Transactional store and ownership (complete)** | Implement typed CRUD/indexed reads, snapshots, conditional commit, counters, bounded retries, durable error handling, pools and cross-VM owner fencing. | Shared store conformance passes on real PostgreSQL; absent-row races, rollback, serialization, same-instance startup, dead owner, lost commit acknowledgement and connection reuse pass. No effect is dispatched before commit. |
| **PG-3 — Full engine/SDK parity (complete)** | Wire configuration and all workflow, budget, capacity, retry, schedule, usage/report and query paths to PostgreSQL. Replace unbounded operational scans with explicit bounded/indexed paths where necessary. | Existing native and SDK behavior passes on PostgreSQL; IDs/digests/cursors/totals match fixtures; failed/revoked/stale commands cannot partially write; real restart suspends uncertain work. |
| **PG-4 — Host effects, outbox and examples (complete)** | PostgreSQL receipts/fences/claim storage; explicit transaction handle for host SQL mutation; migrate dashboard and remote fixture business state; update helpers and embedded examples. | Effect and receipt commit/rollback together; cancellation wins correctly; duplicate dispatch/lost replies/crashed claim owners preserve bounds; separate receiver DB and stale-owner tests pass. |
| **PG-5 — Offline migration and rehearsal (complete, revised scope)** | Pinned schema-9 Mnesia exporter, manifests/checksums, bounded resumable PostgreSQL importer, inactive staging state, verification and activation procedure; explicit host-state migration hooks. | Full fixture migrates without loss; interrupted import resumes; altered/unsupported/orphan/conflicting sources fail; activation is atomic; rollback rehearsal works before new execution. Preview-data transfer waived by the user on 2026-09-24. |
| **PG-6 — Qualification and operating runbooks** | PostgreSQL-backed full release runner, fresh-package consumers, browser checks, restore drills, unavailable-primary cases and retained-history benchmarks. | All gates below pass on one unchanged candidate; documented restore timings/resource envelope, backup evidence and known limits; no hidden Mnesia runtime requirement. |
| **PG-7 — Fresh PostgreSQL rollout (complete)** | Provision a fresh database and host schema, configure PostgreSQL runtime/defaults, restart the selected preview and verify normal operation. Existing Mnesia test data is not imported. | The running host uses PostgreSQL; smoke workflow, reports, receipts and restart/replay checks pass; no implicit Mnesia fallback. |
| **PG-8 — Remove Mnesia and close transition** | Delete production Mnesia modules/defaults/dependencies and legacy live import API; retain immutable legacy migration tooling outside shipped runtime; final docs/release qualification. | Fresh release runs without Mnesia or an Mnesia directory; only PostgreSQL is documented as durable; final full suite/package/browser/recovery tests pass after removal; transition closed. |

PG-1 selected `epgsql` 4.8.0 and `pooler` 1.7.0 after checking connection ownership,
cancellation, reconnect, TLS verification and Erlang/OTP 29 support. PG-2 adds database instance
ownership/fencing separately from the connection pool.
Do not build a bespoke general-purpose pool if an existing option meets the contract.
Provide SQL migration files with checksums and a migration lock; startup validates the
schema instead of silently upgrading a shared production database. Use separate
runtime/migration credentials, certificate verification outside explicitly local test
fixtures, redacted connection errors and parameterized SQL. Database identity/pool
references belong in instance configuration, not browser commands. Test all clients
without a second durable backend feature matrix.

Version discipline: PostgreSQL migration versions form a new independent sequence;
source Mnesia schema 9 is a migration input, not PostgreSQL schema version 9. Keep
native command/result `schema_version: 1` and existing digest schemes unchanged where
semantics are preserved. Ship the database requirement and changed host-helper APIs
in an explicitly announced package release (proposed 0.2.0 across first-party packages),
with old-to-new configuration/callback examples. Old `storage: :mnesia` configuration
must fail with migration guidance after removal, never select PostgreSQL or ETS silently.

PG-4 details: `Loom.Effects.complete` needs an explicit SQL transaction context so the
host cannot accidentally use another pool connection for its business write. Treat
this Mnesia-specific helper signature/configuration change as an intentional SDK
migration, with examples. Preserve bounded namespace counts, operation bindings,
receipt strings, cancellation tombstones and original deadlines. Preserve outbox
claim epochs/tokens and attempt limits; transport runs after commit. Do not add a new
promise of atomic enqueue with arbitrary application transactions unless its explicit
API and tests are included. Remote application databases remain independently owned.

## Offline migration and cutover runbook

The following legacy-transfer procedure remains available for deployments that
choose to retain Mnesia data. The current rollout will start with fresh PostgreSQL,
so this procedure is not a prerequisite. PG-5 does not change the running preview;
the fresh-database switch follows qualification in the later rollout phase.
Implementation tests use disposable databases.

### Source support and export

- First supported source: the current **scoped Mnesia schema 9**, including all logical
  namespaces and counters. Other versions must be upgraded using their pinned compatible
  release in a disposable clone first; preserve the original backup. Historical standalone
  records must first pass their existing supported import path or receive an explicit
  unsupported-source report. Do not claim arbitrary historical conversion.
- Stop submissions, operator mutations, schedulers, reporting producers, outbox dispatchers
  and every process writing source state. Quiesce the host business databases and account
  for remote workers. Pause desired schedules through supported commands; preserve those
  intentional changes in the export. Do not silently reinterpret unpaused schedules.
- Take a verified full backup before any upgrade/export. Preserve matching external business
  state, receiver incarnation, credentials/key references, signing material, effects/fences,
  outbox rows, external artifact repositories and the applied code/policy versions.
- Export from an isolated, pinned legacy tool. Read the source; write only an export bundle.
  Inventory every physical/logical table, attribute/version, instance and trusted scope.
  Unknown nonempty tables must be classified as host-owned or unsupported; never dropped.
- Use a bounded streaming, versioned manifest with per-chunk and full content hashes,
  counts, counter floors and schema/codec versions. Preserve IDs, canonical digest inputs,
  timestamps, workflows, all attempts, reports/audits, command/import receipts, reservation
  states, retries, schedule cursors/occurrences and paused states. Export no private contents
  or credentials to routine logs. Secure bundles like database backups.
- Host tables are not automatically made into Loom tables. The example-host migration must
  transfer its documents, receipts, receiver identity and fixture authority together; custom
  deployments provide a checked manifest/migration for their own host state. Unresolved host
  state blocks activation, rather than pretending workflow data alone is sufficient.

### Import, verification and activation

1. Create a fresh target database/schema at the pinned PostgreSQL migration version.
   Register target instances as **importing**, unable to acquire execution ownership.
   The runtime must not initialize default controls into the empty import target.
2. Validate source identity, versions, bounds, digests, ownership relations, known enums,
   signatures/bindings and counter floors before activation. Preserve existing receipt/digest
   bytes; use an explicit codec to reconstruct native values. Reject orphan records or
   unsupported data rather than silently dropping fields.
3. Import bounded chunks transactionally. Store chunk receipts, hash and migration ID in the
   same transaction as their rows. Same manifest replay resumes safely; different content
   under the same import identity or a nonempty unrelated target fails. Partial import is
   admin-only staging data, never a partially functioning Loom instance.
4. Verify counts and deterministic per-entity/whole-source hashes and relationships. Through
   admin read-only verification, compare public projections for terminal, waiting, failed,
   cancelled, suspended and uncertain runs; controls; budgets; all attempts; report revisions;
   command replay receipts; schedule identities; and artifact metadata/bytes where available.
   The verification harness must prevent dispatch, counter allocation and claim mutation.
5. Atomically mark the verified migration ready while admission/dispatch are still disabled.
   Retire old writer credentials/processes. Starting the new owner follows normal conservative
   recovery: terminal work stays terminal, interrupted work suspends, reservations/receipts
   remain intact. Imported in-flight outbox claims stay uncertain and require inspection;
   migration must not renew deadlines, reset attempt limits or directly resend effects.
6. Reopen access and admission deliberately after verification. For the existing dashboard
   preview, preserve the paused schedules and create no new sample unless explicitly testing
   an isolated clone or the user requests a sample. For other deployments, explicitly review
   the original next-due/misfire policy before resuming schedules or delayed retry dispatch.
7. Keep the frozen source backup/export and migration receipts under the agreed retention
   policy. PostgreSQL is now authoritative. A separate backend cannot continue accepting
   late reports; producers reconnect/replay their stable report identities against PostgreSQL.

### Rollback boundary

Before PostgreSQL accepts new commands/effects, an abort may discard the staged target
and reopen the untouched source only after its external-worker/fence state is verified.
After PostgreSQL has accepted new work, switching back to the old Mnesia snapshot can
lose receipts and duplicate external effects. There is **no automatic reverse migration
or dual-write rollback**. Stop admission and recover forward on PostgreSQL, or use a
separately reconciled recovery plan. Retaining a backup does not make post-cutover
rollback safe. The one-time migration must explicitly identify this boundary.

## Qualification matrix and how we will test

Use real PostgreSQL instances for persistence/locking claims. ETS tests cover only pure
logic/fast fixtures. Keep deterministic local workers and no billable provider calls.
Every gate records exact source revision, driver/server/image versions, settings,
commands, logs and expected outcomes. Do not hide failed attempts with rewritten reports.

| Area | Required cases |
| --- | --- |
| Schema/codec | Empty/repeated/concurrent migration, incompatible/newer schema, runtime role denied DDL, lossless identities/Unicode/NUL/null/native keys, digest stability, oversized/malformed imports. |
| Transaction safety | Atomic state/event/receipt commit, rollback of partial changes, concurrent conditional update, first-insert/idempotency races, stale revisions, deadlock/serialization retry bounds, counter rollback/commit ordering, read snapshot consistency, killed borrower cleanup. |
| Durability/outage | Crash before commit, after server commit before client acknowledgement, commit timeout, DB shutdown/restart, backend termination, pool exhaustion, ownership connection loss, interrupted command lookup/replay, no premature dispatch or false success. |
| Instance ownership | Two independent BEAM VMs contend for the same instance; second owner rejected; different instances coexist; replacement owner advances epoch; old owner cannot write/complete/dispatch as current; external ambiguous effects stay uncertain. |
| Workflow parity | DAG dependencies, approvals/rejection, cancellation, reconciliation, continuation, immediate/delayed retries, repairs, bulk commands, budgets, admission/local capacity and recurring schedules. Race and crash points remain covered. |
| Reports/queries | Durable attribution, late/corrected usage, 32-revision cap, replay/revocation, rolling pruning, unknown coverage, complete/partial totals, overflow/scan limits, scoped cursors, exact historical selection and all retained attempts. |
| Host boundaries | Atomic business effect plus receipt, cancellation before/after completion, outbox duplicate delivery and lost replies, bounded expired claims, durable receiver identity, current authority, helper transaction misuse and independent remote database outage. |
| Migration | Current schema-9 fixtures (preview transfer waived); import interruption/resume; changed manifest; unsupported/orphan rows; conflicting target; exact preserved IDs/receipts/signatures/audits; no work dispatched during import; safe pre-activation abort. |
| Backup/restore | Logical backup restore and physical base-backup/WAL/PITR drill into isolated databases; restore application state, receipts and schema together; interrupted work suspends; explain/reconcile any newer external effects. Measure recovery time and data-loss boundary. |
| Consumers/UI | Fresh Erlang and Elixir consumers, coding/non-coding workloads, Phoenix dashboard, browser keyboard/mobile/reconnect, private artifact downloads/revocation, prod release with no Mnesia boot dependency. |
| Security/config | Trusted scope on every SQL path, colliding tenant/application IDs, no pool session context leakage, no credential leakage, verified TLS, bad role/schema/config fails closed. This does not by itself qualify public SaaS isolation. |

Performance gates:

- Reproduce the existing [D4 workload and thresholds](dashboard-load-qualification.md)
  on PostgreSQL first: 1,000 retained primary runs, eight viewers, four SDK readers
  and four workers. Compare full workload latency and resources, not isolated inserts.
- Add repeatable 10,000- and 100,000-run retained-history fixtures, a 60-minute mixed
  read/write soak, and recovery measurements at each tier. These are test targets,
  not promised production capacity. In PG-1 record fixed hardware, graph/payload sizes,
  query mix, limits, and numeric p95/p99/startup/memory/disk/connection budgets before
  measuring; do not move failing thresholds to declare success.
- Inspect `EXPLAIN (ANALYZE, BUFFERS)` for creation/finish cohorts, attempts, receipts,
  due work and report aggregation. Report pool wait, locks/retries, WAL growth, database
  size, BEAM/process growth and restore duration. Bound pages/chunks; avoid one process
  or one loaded record for every historical row on normal dashboard requests.
- If the larger tiers fail due to engine lifecycle or a new capacity requirement,
  record the limit and finish the necessary bounded fix before claiming that tier.
  Do not silently turn this transition into automatic HA or a retention product.

Developer interfaces (foundation, store and engine integration runners exist; later commands remain planned):

```sh
# PG-1: starts only a disposable, pinned development database.
python3 scripts/check_postgres_foundation.py --output /tmp/loom-pg1-check

# PG-2: implemented storage/transaction/ownership conformance.
python3 scripts/check_postgres_store.py --output /tmp/loom-pg-store-check

# PG-3: full native engine/SDK parity, payload and failure/recovery gate.
python3 scripts/check_postgres_engine.py --output /tmp/loom-pg-engine-check

# PG-5 first checkpoint: implemented pinned export and bundle verification.
python3 scripts/check_legacy_export.py --output /tmp/loom-pg5-export-check

# PG-5 second checkpoint: implemented inactive-target archive staging.
python3 scripts/check_postgres_staging.py --output /tmp/loom-pg5-staging-check

# PG-5 third checkpoint: native projection and exact record preservation.
python3 scripts/check_postgres_projection.py --output /tmp/loom-pg5-projection-check

# PG-5 fourth checkpoint: read-only engine identity and protocol preflight.
python3 scripts/check_postgres_semantics.py --output /tmp/loom-pg5-semantics-check

# PG-5 completion gate: full isolated SQL migration rehearsal.
python3 scripts/check_postgres_migration.py --output /tmp/loom-pg-migration-check

# PG-6.1: functional one-candidate release with PostgreSQL enabled explicitly.
# Set CHROMIUM_PATH if Playwright's matching browser is not installed.
python3 scripts/check_postgres_release.py --output /tmp/loom-pg-release-check
```

The harness should discover connection settings from protected environment/config,
never put passwords in command arguments or reports. It must refuse destructive
cleanup outside its explicitly created test database. The final runner may reuse
`check_d3_release.py` internally, but must not silently execute only the old Mnesia
profile. Numeric test counts may change; preserve the required scenarios rather than
optimizing for the old count. Add reproducible CI setup if the project lacks it.

## Removal and final definition of done

The transition closes only after all of these are true:

- [ ] PostgreSQL is the default and only supported durable store in code, config and docs.
- [ ] Store, host effects and outbox helpers use PostgreSQL with the qualified guarantees.
- [ ] All public workflow/query/dashboard semantics pass; intentional storage/helper API
      changes and the external database requirement are documented for embedded users.
- [x] The selected deployment starts and restarts correctly on fresh PostgreSQL;
      existing Mnesia test data is intentionally excluded under the user's scope decision.
- [ ] Mnesia code/dependencies and live legacy import entry points are removed from normal
      releases. The legacy exporter is pinned to its old runtime in a separate offline tool,
      with a fixture bundle enabling final importer tests without Mnesia installed.
- [ ] PostgreSQL backup/restore, ownership, commit-ambiguity, outage and bounded workload
      evidence is recorded against the final source after backend removal.
- [ ] Fresh packages and releases, both examples and the existing dashboard work against
      PostgreSQL; there is no implicit ephemeral fallback.
- [ ] The qualification document states measured limits and pending SaaS/HA work honestly.
- [ ] The transition plan is closed; Airlock and shared-service implementation can be
      scheduled separately without reopening D6 or maintaining a second durable backend.

Next action: **PG-8 step 2 — move remaining legacy-backed tests to PostgreSQL**.
[PG-8 step 1](../pg8-mnesia-removal.md) is complete: pinned synthetic legacy inputs
and the offline importer are qualified with Mnesia unavailable. Runtime backend
and dependency removal remain later steps. PG-7 is complete; the selected preview
on 4115 uses PostgreSQL. At the user's request to
move on because of time pressure, keep PG-6 large-history/load qualification open;
do not start the three one-hour soaks as a prerequisite for this development
preview or claim those tiers passed. The complete functional and operating runners have now passed together on
one unchanged candidate. Schema 9 and explicitly approved larger-cohort limits are implemented.
The separately proposed cache/freshness changes are deferred with the workload
work. See the [PG-7 completed rollout](../pg7-fresh-rollout.md) and
[PG-6 evidence and remaining gates](../pg6-release-qualification.md).

PG-5 is closed by the [qualified fixture and scope decision](../pg5-migration-rehearsal.md).
The user requires a fresh PostgreSQL deployment, so legacy test-data import and
reconciliation are not prerequisites. Runtime/default changes and the fresh preview
rollout subsequently completed in PG-7; the running preview now uses PostgreSQL.
The two-instance embedded host and fresh package/release consumers are qualified
([evidence](../pg4-embedded-host.md)). The dashboard's SQL business state,
fail-stop supervision, host suite, recovery, release boot and browser flows are
qualified ([evidence](../pg4-dashboard-host.md)). The remote host's authenticated
transport and seven-VM recovery also pass ([evidence](../pg4-remote-host.md)).
Durable receiver identity is implemented
([contract and evidence](../pg4-receiver-identity.md)). PostgreSQL host receipts/fences,
the explicit SQL callback context and outbox claims/epochs are implemented
([effects](../pg4-effects.md), [outbox](../pg4-outbox.md)). Keep using disposable databases for qualification; the selected preview now has
its own persistent PostgreSQL database. Mnesia removal belongs to PG-8.

## References checked 2026-09-22

- [Native Erlang driver](https://github.com/epgsql/epgsql).
- [PostgreSQL transaction isolation](https://www.postgresql.org/docs/current/transaction-iso.html).
- [Explicit locks](https://www.postgresql.org/docs/current/explicit-locking.html).
- [Commit durability](https://www.postgresql.org/docs/current/wal-async-commit.html).
- [JSON versus JSONB behavior](https://www.postgresql.org/docs/current/datatype-json.html).
- [Continuous archiving and recovery](https://www.postgresql.org/docs/current/continuous-archiving.html).

The phase choices, schema grouping and qualification targets are Loom design decisions;
the references document underlying facilities and do not establish Loom guarantees.
