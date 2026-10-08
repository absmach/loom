# PG-4: PostgreSQL embedded host and package consumers

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../README.md) and
> [current status and roadmap](../internal/roadmap.md). Original evidence and limits remain below.

**Status:** implemented and qualified, completing the remaining PG-4 example
integration. The next phase is PG-5 offline migration and rehearsal.

## Host boundary

The two-instance embedded example defaults to PostgreSQL for development and
release execution; ordinary tests remain ephemeral ETS. One supervised finite
pool serves the distinct `example-a` and `example-b` namespaces. Runtime settings
come from explicit environment configuration, with verified TLS by default and
an explicit loopback-only plaintext fixture option. Password callbacks are created
at pool startup so release runtime configuration contains no serialized closures.

Schema migration and runtime grants are explicit maintenance operations. Startup
validates the schema, rejects missing configuration/schema, and never falls back
to another store or performs DDL. The pool owner and both instances are temporary,
significant children: pool loss or loss of either native owner stops the whole
host. Explicit restart recovers the existing namespaces. Normal shutdown stops
instances before removing their pool.

`LOOM_STORAGE=mnesia` retains the legacy compatibility profile during the staged
transition. Mnesia remains packaged in load mode; PostgreSQL executions assert it
is stopped. Selecting PostgreSQL does not migrate old Mnesia data.

## Qualification

```sh
python3 scripts/check_postgres_embedded.py --output /tmp/loom-embedded-postgres-check
python3 scripts/check_embedded_package.py
```

The PostgreSQL wrapper uses the pinned disposable primary and separate databases
for lifecycle, path consumer, Git consumer and release checks. It verifies:

- Empty schema rejection without implicit DDL or fallback; runtime DDL denial.
- Pool loss and loss of either native instance owner stop both instances and the
  host pool. Explicit restart retains both completed/cancelled workflow lists.
- Fresh path and exact-commit Git consumers compile and execute the same fixture
  using PostgreSQL, with scoped event delivery and cross-instance query rejection.
- The Git dependency locks the exact local snapshot. The original source snapshot
  is deleted before its production release is built. Packaged SQL migrations,
  driver and pool are present; coding application/runtime modules are absent.
- Two normal release boots retain prior runs in both namespaces. A third VM halts
  abruptly after both runs reach approval. A fourth replays original submission
  receipts, verifies suspended recovery, explicitly resumes, preserves operation
  attempts and approval evidence, and completes without creating duplicate runs.
- Mnesia stays stopped in every PostgreSQL execution. Source fingerprint and
  disposable database cleanup are checked by the wrapper.

The ordinary package runner separately preserves its two fresh ETS consumer tests
and two Mnesia release boots. The main release runner includes both profiles.

## Evidence and limits

Passed 2026-09-24: `/tmp/loom-pg4-embedded-2/report.json`, source SHA-256
`ecdea5fda65ec63b561a9803cf1ecdbb47f53b7de883807c1af6ea16009b71aa`.
Foundation (4 tests), lifecycle checks, two fresh PostgreSQL consumer tests, four
release boots, unchanged-source verification and database cleanup passed. The
isolated consumer snapshot was `614f1a56d4d15eb011acf79dbaad47784fe48bea`.

`/tmp/loom-pg4-embedded-legacy.log` records the passing legacy package check (two
ETS consumer tests and two Mnesia release boots). The default host test, Elixir
format checks, Python syntax, architecture boundary and whitespace checks passed.
The full combined release suite was not rerun for this host-only checkpoint.

These are local package snapshots, not published SDK releases. PostgreSQL runs on
one tmpfs-backed disposable primary; the checks do not establish power-loss,
backup/restore, failover or performance guarantees. The embedded fixture uses
read-only deterministic operations; transactional host mutations and outbox
behavior are covered by the other PG-4 records. Full PostgreSQL release/restore/
performance qualification remains PG-6. Offline migration is PG-5; live cutover and
Mnesia removal remain PG-7 and PG-8.
