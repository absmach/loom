# PostgreSQL development fixtures

PostgreSQL is Loom's only durable runtime. Current engine schema is **21**;
explicit ETS remains available for isolated fixtures. Use [Getting started](../../docs/getting-started.md)
for a persistent demo, [Configuration](../../docs/configuration.md) for connection
settings and [Operations](../../docs/operations.md) for deployment and recovery.

## Fixture profile

- PostgreSQL 18.6, pinned by image digest in Compose.
- Native Erlang `epgsql` 4.8.0 and `pooler` 1.7.0, locked in Rebar/Mix.
- A writable primary with `fsync=on`, `full_page_writes=on` and
  `synchronous_commit=on`; direct sessions, without transaction-mode proxies.
- Separate migration and runtime roles. Runtime credentials have DML/schema-usage
  grants and cannot migrate. Reapply grants after migrations add objects.
- [init.sh](init.sh) creates the runtime role with the password in
  `LOOM_PG_RUNTIME_PASSWORD`, or in the file `LOOM_PG_RUNTIME_PASSWORD_FILE` names
  (Docker and Kubernetes secrets; trailing newlines are dropped). Setting both is an
  error.
- Temporary TLS certificates and loopback ports for disposable functional tests.
  Remote hosts must verify certificates; plaintext is restricted to explicit
  literal-loopback development connections.

## Selecting a check

From the repository root, with Docker, OpenSSL, Python, Erlang/OTP and rebar3:

```sh
python3 scripts/check_postgres_foundation.py --output /tmp/loom-foundation-check
```

Choose a new output directory. This runner creates a uniquely named Compose project,
generates credentials, runs real database tests and removes its owned containers
and temporary data. It retains sanitized logs and a report with source fingerprint
and image digest. The functional database is tmpfs-backed: a pass does not establish
disk-loss recovery or backup durability. Bare EUnit foundation tests cover only
pure codec/configuration paths unless the runner installs the database fixture.

Use the [testing catalogue](../../docs/internal/testing.md) to choose store, engine,
SDK, host, service or release checks. The current broad functional entry point is
`python3 scripts/check_postgres_release.py --output /tmp/loom-release-check`;
it additionally needs Elixir/Mix and browser tooling. Do not run the entire matrix
for an unrelated documentation or local contract change.

Backup, physical restore, PITR and outage rehearsal use
`python3 scripts/check_postgres_operations.py --output /tmp/loom-operations-check`.
This runner uses uniquely owned persistent `_build/loom-pg6-*` media and rejects
tmpfs, ramfs and overlay. `--only backup` selects a development subset. Reports are
candidate-specific; see the [evidence index](../../docs/internal/qualification/README.md).
Never point these fixtures at an existing preview or production database.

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

Pool callbacks are trusted, short database-only operations. The store provides
bounded transaction retries, ownership epochs, nested contexts, coherent snapshots
and explicit unknown-commit errors. A lease deadline closes its connection; it
cannot interrupt arbitrary
non-database work inside a callback. Do not use these helpers to dispatch effects.

Connection keys, defaults, maxima and TLS rules have one reference in
[Configuration](../../docs/configuration.md#postgresql-connection-map).

## Schema and codec boundary

The ordered [migration manifest](../../apps/loom_store/src/loom_pg_migrations.erl)
and [SQL files](../../apps/loom_store/priv/postgres) define the current schema.
Runtime startup checks exact versions, checksums and structural fingerprints; it
never migrates or falls back to a different store. Keep existing migration files
immutable and add new migrations explicitly.

IDs, scopes, names and canonical payloads use byte storage, preserving arbitrary
binary/NUL content. Status/time/revision columns provide typed projections. Payloads
use the versioned `loom-term-v1` tagged JSON envelope: atom/binary keys remain distinct,
`undefined` and `null` differ, and tuples/maps/lists round-trip. Atom decoding uses
existing atoms only; the runtime must load the relevant code/enum vocabulary before
reading. This intentionally is not an arbitrary cross-language JSON API.

The codec bounds encoded size (4 MiB), aggregate input, nodes (200,000) and depth
(64); it rejects executable terms, PIDs, references, improper lists, unknown atoms,
noncanonical encodings and integers outside the existing safe-integer envelope.
Accumulated histories, command receipts and combined attempt evidence use split
collections without raising single-row limits. Typed projections support indexed
queries while payloads retain authority. Larger query bounds do not establish
capacity for arbitrary retained history. See [collection limits](../../docs/configuration.md#dashboard-collection-limits).

Earlier transition milestones and their failed/passing candidates are retained in
the [archive](../../docs/archive/README.md); they are not setup instructions.
