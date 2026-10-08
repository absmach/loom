# PostgreSQL operations and recovery

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../README.md) and
> [current status and roadmap](../internal/roadmap.md). Original evidence and limits remain below.

This runbook covers the explicit PostgreSQL runtime introduced in PG-1–PG-5.
PG-7 completed the fresh preview deployment on port 4115; see the
[rollout record](pg7-fresh-rollout.md) for its manifest, restart command and preserved
legacy store. Recover this preview forward on PostgreSQL. PG-8 removed the legacy
runtime backend and refreshed the preview; see [its closure record](pg8-mnesia-removal.md).
Existing Mnesia test data does not need importing. Migration closure and evidence
limits are recorded in [PG-6 qualification](pg6-release-qualification.md).
For general host deployment guidance, start with [Operations](../operations.md).

## Database and runtime setup

Use the pinned PostgreSQL image and initialization example in
[examples/postgres](../../examples/postgres/README.md). Run schema migrations with
the administrative identity before starting a runtime. Apply runtime grants after
migration. A runtime checks the schema; it cannot bootstrap or repair it and must
not fall back to another backend when PostgreSQL is unavailable.

Set `LOOM_STORAGE=postgres`, database host/port/name, runtime username/password and
the appropriate TLS mode in the host's deployment configuration. The qualification
fixture uses loopback-only published ports and `LOOM_PG_TLS=local`; a remote
deployment must use certificate verification. Keep migration credentials separate
from runtime credentials. Preserve the host's receipt verification authority and
receiver identity alongside the database. A restored receipt that the host can no
longer verify is not a recovered effect.

The measured profile fixes an eight-connection pool and one dedicated ownership
connection per instance. Reserve administrative capacity separately. Use bounded
checkout, statement, lock and transaction timeouts; do not compensate for overload
by opening unbounded connections. The fixed qualification settings and hardware
requirements are in [PG-1 performance gates](pg1-qualification.md#fixed-later-performance-gates).

## Backups

Maintain both logical backups and physical backups with a continuous WAL archive.
`pg_dump -Fc` is a portable database-level backup; restore it into an independently
initialized cluster with the required roles and `pg_restore --exit-on-error`.
Roles, deployment secrets, external artifact stores and host receipt keys require
their own protected backup policy. A database dump alone does not supply
point-in-time recovery. See [PostgreSQL's pg_dump documentation](https://www.postgresql.org/docs/18/app-pgdump.html).

Use `pg_basebackup --wal-method=stream --manifest-checksums=SHA256` for a physical
base backup. Run `pg_verifybackup` before accepting it, and rehearse an actual
restore. Manifest verification detects damaged files but cannot establish that a
recovered Loom host preserves application behavior. See the official
[base-backup](https://www.postgresql.org/docs/18/app-pgbasebackup.html) and
[verification](https://www.postgresql.org/docs/18/app-pgverifybackup.html) references.

Continuously archive completed WAL segments to durable storage. An archive command
must return success only after the bytes are durable; if a filename already exists,
verify that its contents match. Alert on archive failures and archive storage growth.
Retain an uninterrupted WAL chain from each retained base backup through the desired
recovery target. Encrypt and restrict access to backups: they include workflow
inputs, outputs and private evidence. A same-disk qualification archive tests
recovery mechanics; it does not provide protection against loss of that disk.

## Restore and point-in-time recovery

1. Stop the affected host and isolate the old primary from writers. Preserve its
   files for investigation. Select a validated backup and recovery target.
2. Restore into an isolated destination with matching PostgreSQL major version and
   extensions. Logical restore requires pre-created roles. Physical restore requires
   correct PostgreSQL file ownership and the corresponding server configuration.
3. For PITR, configure `restore_command`, an explicit recovery target and recovery
   action, then create `recovery.signal`. Start PostgreSQL and inspect the recovery
   log. Confirm it reached the requested target before allowing writes. The fixture
   uses a named restore point between two independently committed marker writes.
4. Confirm the schema version and runtime grants. Restore the host's matching
   receipt verification material. Start one explicit owner for the recovered
   instance; a competing owner must be rejected.
5. Verify completed workflow state, attempts, event sequences, submission and signed
   approval replay, usage/report revisions, effect acknowledgements, cancellation
   fences, outbox rows and receiver identity. Work interrupted while executing must
   remain conservatively suspended when its effect outcome is uncertain.
6. Reopen the host again and repeat the evidence checks. Confirm post-target writes
   are absent for PITR. Only then point the intended runtime at the restored primary.
   Record elapsed recovery time and any excluded external systems.

The PostgreSQL recovery configuration is described in the official
[continuous archiving and PITR guide](https://www.postgresql.org/docs/18/continuous-archiving.html).
Never infer that an external effect did not happen merely because its database row
is absent after restoring an earlier point. Resolve it using the original operation
identity and the host's independent receipt/fencing protocol before continuing work.

## Outages, contention and uncertainty

Ownership connection loss stops the SQL instance. Restore connectivity and restart
the host explicitly after verifying the primary. Do not start replacement workers
under a stale owner. Recovery must preserve completed state and suspend uncertain
in-flight work; a connection failure is not permission to execute it again.

On pool exhaustion, inspect checkout latency, active borrowers and long statements.
A checkout timeout must return a bounded failure without leaking a slot. On server
connection exhaustion, use reserved administrative capacity to identify excess
clients, reduce the source of connections and verify that fresh runtime checkouts
succeed after capacity returns.

Inspect `pg_stat_activity`, `pg_locks`, lock wait events and `pg_stat_database.deadlocks`
for contention. Serializable retries are bounded and apply only to database-only
callbacks. Policy and effect dispatch must not be repeated as transaction retries.
A lost COMMIT response is ambiguous: read the durable command/receipt by its original
identity before deciding the next action. Keep original request identities when
retrying a public idempotent command.

## Rehearsal and evidence

From the repository root, with Docker and the existing Erlang/Elixir toolchain:

```sh
python3 scripts/check_postgres_operations.py --output /tmp/loom-pg6-operations
```

The directory must be new. Database files, backups and WAL archive live on the
workspace's persistent filesystem under a uniquely owned `_build/loom-pg6-*`
directory. The runner rejects tmpfs/ramfs/overlay for these media. It records the
filesystem, hardware, fixed database settings, candidate fingerprint, commands,
restore timings and scenario results. It deletes only its own containers and media
in cleanup, retaining reports/logs, a logical backup and the physical manifest in
the evidence directory. Its generated credentials are redacted from logs.

The operating drill includes a deliberately damaged physical backup that must fail
verification, independently restored logical and physical clusters, PITR, two host
reopens per restored cluster, persistent-storage transaction fault tests, pool/lock
exhaustion and a primary SIGKILL followed by recovery. `--only backup` is a development
subset and does not qualify the complete operating-failure checkpoint.

A passing rehearsal is evidence for that candidate and machine only. It does not
establish off-site backup retention, automatic failover, high availability or a
production recovery-time commitment. Acceptance also requires the fixed load tiers
and the final shared-candidate release matrix.

## Remote-worker schema 10

Schema 10 adds indexed remote-attempt discovery and held-reservation projections.
Deploy it with the administrative migrator before starting this service version,
then apply runtime grants. The schema 9→10 migration reads frozen tagged fields
without interning application atoms and preserves existing attempt payload bytes,
including split collections. Malformed source records abort the migration atomically.
The [service qualification](service-worker-qualification.md) records upgrade evidence.

Worker journal directories and external effect receipts need their own persistent
storage. Opt-in remote reattachment observes original attempts after coordinator
restart; it never reassigns an expired claim or recreates missing effect evidence.
Database restore cannot substitute for receipt inspection after an external effect.
