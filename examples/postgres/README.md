# PostgreSQL development fixtures

This is the reference for the current PostgreSQL profile and disposable integration
fixtures. For a persistent runnable demo, use [Getting started](../../docs/getting-started.md).
For host configuration and deployment, use [Configuration](../../docs/configuration.md)
and [Operations](../../docs/operations.md). PostgreSQL is the only durable runtime;
core schema is **9** and migration closure is [recorded](../../docs/internal/pg6-release-qualification.md).

The runner catalogue below is for selecting relevant integration checks, not a
sequence every developer must run. Existing previews are never fixture targets.

## Run the qualification

From the repository root, with Docker Compose, OpenSSL, Python 3, Erlang/OTP 29
and rebar3 available:

```sh
python3 scripts/check_postgres_foundation.py --output /tmp/loom-pg1-check
```

Use a new output directory each time. The runner chooses a free loopback port,
generates separate random database passwords and temporary TLS certificates, starts
a uniquely named Compose project, runs the real PostgreSQL tests, then removes its
container/network and temporary database/certificates. It retains sanitized logs and
`report.json`, including the image digest, source fingerprint and result. No existing
preview/database or model provider is contacted. Docker image and Hex dependencies
require network access or a populated cache. The database is tmpfs-backed: this is a
functional fixture, **not** a disk/host power-loss or backup qualification.

The same command is the CI entry point on a Linux runner with the prerequisites
above and a working Docker daemon. Publish the output directory as an artifact;
a nonzero exit or a report other than `passed` fails the job. Run the repository's
existing release qualification separately to check current consumers and dashboard:

```sh
python3 scripts/check_d3_release.py --output /tmp/loom-pg1-release-check
```

The release runner also needs its normal Node/Playwright dependencies. If the default
Playwright browser is absent, set `CHROMIUM_PATH=/path/to/chrome` to an installed
browser executable. This is not needed for the PostgreSQL-only command.

`rebar3 eunit --module=loom_pg_foundation_tests` alone runs only the three pure
codec/configuration tests. The disposable runner enables the fourth, real-database
scenario; an ordinary EUnit pass does not establish PostgreSQL integration coverage.

## PG-2 store qualification

```sh
python3 scripts/check_postgres_store.py --output /tmp/loom-pg2-check
```

This includes the foundation checks and adds a separate disposable database for
shared CRUD/index conformance, transactional races/snapshots/retries, ownership
across BEAM VMs, abrupt owner loss and a proxy-injected lost commit reply. See
[PG-2 details](../../docs/internal/pg2-qualification.md). Current SQL schema is **9**. The following explains its incremental history. `0003_engine_events.sql` removes a uniqueness
assumption that conflated operational event IDs with workflow revisions.
`0004_recovery_index.sql` adds an index for active/cancelling workflow recovery.
`0005_accounting.sql` and its transactional backfill add exact accounting
projections and correction receipt indexes; see the [accounting record](../../docs/internal/pg3-accounting.md).
`0006_pending_work.sql` and its backfill support indexed delayed retries and
paged interrupted-check recovery; see [pending-work qualification](../../docs/internal/pg3-pending-work.md).
The earlier migration files and all retained payloads remain unchanged.

Schema 7 separates accumulated task histories, workflow command receipts and
oversized attempt result fields. Existing inline rows stay readable and normalize
on a later write. Reapply runtime grants after explicit administrative migration.
Older binaries reject the new schema.

## PG-3 engine integration

```sh
python3 scripts/check_postgres_engine.py --output /tmp/loom-pg3-check
```

This includes the PG-1/PG-2 scenarios, creates a third disposable database, runs
engine ownership/shutdown/restart checks, and runs nine native workflow/control
test modules with PostgreSQL replacing their explicit ETS instance fixtures. The SDK
suite also uses PostgreSQL for its shared workflow fixture. It requires Elixir/Mix.
Durable crash/restore and host-helper scenarios use PostgreSQL; component fixtures
may explicitly select ephemeral ETS. The
[PG-3 acceptance record](../../docs/internal/pg3-qualification.md) distinguishes SQL
parity from the later host-helper, offline-migration and full SQL release gates.

The runner also kills a producer VM and starts a clean recovery VM against its
retained workflows. It checks cold-start decoding, suspended interrupted work,
retained reports and receipts, and no operation replay. PostgreSQL instance startup
loads only Loom's installed native module catalogue before reading retained state;
unknown database-supplied atoms are still rejected. See the
[cold recovery record](../../docs/internal/pg3-fresh-vm.md).

## Pinned profile

- PostgreSQL **18.6**; Compose pins the multi-platform image digest.
- Native Erlang **epgsql 4.8.0** and **pooler 1.7.0**, exact versions in rebar/Mix
  declarations and checksums in lockfiles. No Ecto or Elixir runtime dependency is
  introduced into the engine.
- One writable primary with `fsync=on`, `full_page_writes=on`, and per-connection
  `synchronous_commit=on`. Other PostgreSQL majors and read replicas are rejected.
- Direct database sessions; transaction-mode proxies/PgBouncer are not qualified.
- `loom_migrator` owns DDL in the fixture; `loom_runtime` receives schema usage and
  DML privileges but cannot create tables or alter migration metadata. The fixture
  bootstrap user is a superuser for setup; a production migrator need only own the
  Loom schema and have the necessary administrative grants.

## Internal interfaces

These native functions support the explicit `storage => {postgres, Pool}` instance
option. Elixir hosts may use `Loom.Postgres` and `storage: {:postgres, pool}`:

- `loom_pg_migrations:migrate(Config)` explicitly applies checksummed SQL migrations
  under a transaction-scoped advisory lock. Concurrent/repeated calls are safe.
  Migration failure rolls back all its schema/data changes.
- `loom_pg_migrations:grant_runtime(AdminConfig, <<"loom_runtime">>)` explicitly
  grants runtime access. It accepts a restricted trusted role identifier, never a
  browser/tenant-supplied identifier. Reapply after future migrations add tables.
- `loom_pg_migrations:check(RuntimeConfig)` performs a read-only snapshot check of
  migration versions/checksums and the recorded structural fingerprint. It detects
  altered/missing columns, defaults, constraints and indexes. It never performs DDL.
- `loom_pg_pool:start(TrustedAtom, RuntimeConfig)` checks the schema before starting a
  bounded named pool. `with_connection/2` rolls back and resets session state on both
  checkout and return; failures discard the connection. Borrower death or the lease
  deadline kills the borrowed connection. Names must come from a finite host
  configuration, not dynamically generated tenant atoms. `stop/1` removes the pool.
- `loom_pg_connection:open/1` provides a bounded, unlinked administrative connection;
  callers close it in an `after` block. Connection startup is isolated from driver
  TLS/authentication failures. Query errors expose allowlisted classes rather than
  server messages. SQLSTATE 57014 covers both statement timeout and explicit cancel.

Pool callbacks are trusted, short database-only operations. The separate PG-2 store now adds
transaction retries, ownership epochs, nested store contexts, coherent store
snapshots and an explicit unknown-commit error. Initial public workflow/SDK
activation and error normalization are implemented in PG-3. A lease deadline closes its connection; it cannot interrupt arbitrary
non-database work inside a callback. Do not use these helpers to dispatch effects.

Configuration is a strict map. Required fields are `host`, `database`, `username`
and `password` (a binary or zero-argument function). `tls` defaults to `verify`, using
system trust roots or `cacertfile` and hostname verification. Only literal
`127.0.0.1`/`::1` may use explicit `tls => local` for an unencrypted local fixture.
Credentials are held behind a function in pool/driver specs; that reduces accidental
logging, but it is not encryption or a secret manager.

| Setting | Default | Maximum |
| --- | ---: | ---: |
| `port` | 5432 | 65535 |
| `connect_timeout_ms` | 5000 | 30000 |
| `statement_timeout_ms` | 5000 | 60000 |
| `lock_timeout_ms` | 2000 | 60000 |
| `checkout_timeout_ms` | 1000 | 30000 |
| `transaction_timeout_ms` | 15000 | 120000 |
| `pool_size` | 4 | 64 |
| `queue_max` | 32 | 256 |

All numeric settings must be positive; lock timeout cannot exceed statement timeout.
Startup and connection lease guards allow an additional one-second cleanup margin.
Unknown configuration keys and non-loopback plaintext connections are rejected.
The normal application starts dependencies without opening database connections.

## Schema and codec boundary

Migration `0001_foundation.sql` creates 20 application tables plus the migration
runner's metadata table in the fixed `loom` schema. Composite keys/foreign keys
carry instance and workflow ownership; host effect/outbox namespaces are separate.
Creation/finish cohorts, workflow attempts/costs, due schedules/outbox work and
notifications have explicit indexes. Transactional counter rows preserve the option
to allocate IDs in commit order; no sequence-based event ordering is introduced.

IDs, scopes, names and canonical payloads use byte storage, preserving arbitrary
binary/NUL content. Status/time/revision columns provide typed projections. Payloads
use the versioned `loom-term-v1` tagged JSON envelope: atom/binary keys remain distinct,
`undefined` and `null` differ, and tuples/maps/lists round-trip. Atom decoding uses
existing atoms only; the runtime must load the relevant code/enum vocabulary before
reading. This intentionally is not an arbitrary cross-language JSON API.

The codec bounds encoded size (4 MiB), aggregate input, nodes (200,000) and depth
(64); it rejects executable terms, PIDs, references, improper lists, unknown atoms,
noncanonical encodings and integers outside the existing safe-integer envelope.
PG-2 maps the native records and indexed reads. [PG-3 payload checks](../../docs/internal/pg3-payloads.md)
cover maximum single submissions/results and full activity windows.
[Schema 7 collection storage](../../docs/internal/pg3-qualification.md) preserves
accumulated task histories, workflow command receipts and combined attempt evidence
without raising individual row limits. Earlier binaries
cannot read records that use the expanded depth/node range. No live records are
converted by these checks.

See the [transition plan](../../docs/internal/design/postgresql-transition.md) for
closure scope and the [PG-1 qualification](../../docs/internal/pg1-qualification.md)
for evidence and limits.

Schema 8 adds [durable receiver identities](../../docs/internal/pg4-receiver-identity.md)
for PostgreSQL effect namespaces. Explicitly migrate and reapply runtime grants;
existing receipt rows are preserved and no identity is assigned to populated ledgers.

Schema 9 adds compact workflow/attempt query projections while keeping authoritative
payloads. Older rows without projections remain readable. Runtime schema checks
require the current version; migration and runtime grants remain explicit. Larger
query bounds do not certify 100k-run capacity. See [current limits](../../docs/configuration.md#dashboard-collection-limits).
