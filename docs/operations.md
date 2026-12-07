# Operating a Loom host

Loom runs inside a host application or as the shared Loom Server. Operate the
host release, PostgreSQL database, workers and external storage as one system. The demo preview
scripts are a local development convenience, not a multi-tenant deployment manager.

## Deployment inventory

Keep these identities and resources explicit:

| Resource | What must survive redeployment |
| --- | --- |
| PostgreSQL database | Engine state, receipts, host tables and migration metadata. |
| Instance IDs | Stable namespace identifiers; changing one selects different state. |
| Operation registry | Retained operation names/versions and compatible adapters. |
| Receipt/signing authority | Original keys and verification policy for retained evidence. |
| External state | Business objects, artifact bytes, coding repositories/worktrees and receiver ledgers. |
| Command identities | The host request-to-command mapping used for safe receipt replay. |

The supported database profile is a direct connection to a writable PostgreSQL 18
primary with durable settings. [Coordinator HA](high-availability.md) is opt-in
and has a bounded two-candidate qualification. Database promotion, read replicas,
transaction-mode proxies and production recovery-time commitments are outside that
profile; rehearse them separately in the intended deployment.

## First deployment and upgrades

1. Provision the database and separate migration/runtime roles. Configure verified
   TLS for remote connections and secret retrieval in the host.
2. Before upgrading existing state, retain a validated database backup and the
   corresponding external artifacts and receipt authority.
3. Stop admissions and quiesce affected hosts/workers for the maintenance window.
4. Apply `Loom.Postgres.migrate/1` with migration credentials, reapply runtime grants
   and apply your host's business-schema migrations explicitly.
5. Start the runtime pool and host with runtime credentials, stable instance IDs
   and compatible operation versions. Runtime startup validates; it never migrates.
6. Check host readiness, a scoped read and one appropriate workflow. Preserve the
   revision and evidence without launching every qualification suite.

Current core schema is 21; schema 16 adds `journal_entries` for journaled operations, schema 17 adds `stream_entries` for run output streams, schema 18 adds `memory_entries` for durable memory (moving memory written by schema 17 hosts into it, revisions kept), schema 19 adds the per-run columns the event feed filters on (`history_floor`, `archived`, `retry_scheduled`, filled for existing runs during the migration), schema 20 adds the worker build that claimed each remote attempt (`attempts.worker_build`, filled for existing attempts), which [bad-build recovery](worker-versioning.md#recovering-from-a-bad-build) finds runs by, and schema 21 adds when each undelivered notification is due (`notifications.due_at_ms`, `internal`; those waiting to be retried during the migration are due at once), so reapply runtime grants after migrating. Older binaries may reject a newer schema. Recover forward
with a compatible binary; do not silently switch to another backend or regenerate
keys to make startup succeed. The [database reference](../examples/postgres/README.md)
and [configuration guide](configuration.md) describe connection and schema checks.

For a Mix release, build from the host project with `MIX_ENV=prod mix release` after
resolving dependencies. Your host owns release startup and runtime configuration.
The repository also provides a [packaged service host](../examples/service_host/README.md)
and a [local Compose stack](getting-started.md). There is no root Rebar release.
Run administrative setup without starting workflow execution, then launch the
configured host release.

## Backup and restore

Back up the entire engine schema and relevant host business tables consistently.
A database-only snapshot cannot preserve object-store bytes, Git worktrees, remote
receiver evidence or authority keys. Record the compatible application revision,
schema, operation versions and external-state recovery point with the backup.

Restore into an isolated database first, apply the required runtime grants, and
verify retained IDs, reports, receipts and host evidence before allowing execution.
Do not run the original and restored hosts as independent owners of the same
external effects. A restored database can predate effects that already happened;
compare the original operation identities with external evidence before continuation.

For a logical backup, use `pg_dump -Fc` and restore into a separately initialized
cluster with the required roles and `pg_restore --exit-on-error`. Roles and secrets
need their own backup policy. A logical dump alone does not provide point-in-time
recovery (PITR).

For physical backup, use `pg_basebackup --wal-method=stream --manifest-checksums=SHA256`, verify with `pg_verifybackup`, and rehearse a restore.
Retain a continuous WAL archive from the base backup to the chosen recovery target.
The archive command must acknowledge only durable bytes and verify existing files
before treating a repeated upload as successful. Restrict access to backup media;
it contains workflow inputs, outputs and private evidence.

For PITR, isolate the old primary and external writers, restore matching PostgreSQL
files/configuration, configure `restore_command` and an explicit recovery target,
and create `recovery.signal`. Check the recovery log and target before allowing
writes. Reapply runtime grants where needed and restore matching receipt authority.
Verify retained runs, attempts, event sequences, signed approvals, accounting,
effect acknowledgements, outbox rows and receiver identity. Reopen the restored
host and repeat these checks; confirm post-target writes are absent. Record the
recovery time and any external systems excluded from the drill.

Worker journals and external receiver receipts need independent durable storage.
Neither a missing database row after rollback nor a successful backup manifest
check proves that an external operation did not happen. Keep original operation
identities and use the recovery procedure below.

The [PostgreSQL fixture reference](../examples/postgres/README.md) and
[testing guide](internal/testing.md#broad-checks-only-when-explicitly-needed) describe disposable
rehearsals. Original logical/physical/PITR measurements remain in the
[historical operating record](archive/postgres-operations.md). Those small-fixture
timings do not promise recovery time for another dataset or off-site durability.
Do not copy a running PostgreSQL data directory as an ad hoc backup.

## Recovering interrupted work

When a PostgreSQL owner or pool is lost, the host must stop dependent work. The
SDK's PostgreSQL children are temporary so an automatic restart loop does not
silently reacquire ownership and dispatch again. Investigate the database and
explicitly restart the host once connectivity and authority are restored. With
opt-in HA, follow its ownership/fencing protocol instead of starting an independent
replacement owner.

For each suspended workflow:

1. Read the current snapshot and exact attempt evidence under current authority.
2. Determine whether the original external operation completed, was fenced, is
   still running, or remains unknown. Preserve its operation and command identities.
3. If supported, request **Check outcome** using the adapter's inspection callback.
   Inspection reads existing evidence; it does not execute replacement work.
4. Continue only with verified completed evidence, or retry only with verified
   retry-safe evidence and current authority. Both are explicit commands.
5. If the outcome is unknown, leave it unresolved and investigate the external
   system. A timeout or cancellation request does not prove no effect occurred.

Control errors with `durability: :unknown` may follow a committed command. Recover
connectivity and inspect/replay the same ID and payload. A fresh ID can create an
unrelated request and does not resolve the original ambiguity.

## Clocks, suspends and paused VMs

Loom keeps wall-clock time from the operating system clock. Deadlines, leases,
sleeps, schedules, retry times and the timestamps it signs (push and alert
requests) are all measured against it, so keep host clocks synchronized (NTP or
chrony); Loom compares its timestamps with those of workers, push functions and
webhook senders.

A machine that suspends, or a VM that is paused or live-migrated, comes back with
its wall clock moved forward. Loom follows the jump at once: timers that came
due meanwhile (sleeps, wait timeouts, deadlines, leases) fire within a second of
the resume, and the rest keep their wall-clock times; a clock stepped back makes
the remaining timers wait accordingly. An attempt whose worker slept too is
treated as lost (its lease passed) and retried by the step's recovery policy.
Erlang's own system time is not used for this: it follows the monotonic clock,
which stops during a suspend, and catches up only about a minute after the
resume, so work scheduled in that minute would otherwise lose the whole sleep
from its deadline.

## Database contention

On pool exhaustion, inspect checkout latency, active borrowers and long statements;
keep pool sizes and timeout bounds explicit. Reserve administrative connection
capacity for recovery. Inspect `pg_stat_activity`, `pg_locks`, lock wait events and
`pg_stat_database.deadlocks` for contention. Bounded serializable retries apply to
database-only callbacks; they must never repeat policy callbacks or external effect
dispatch. A lost COMMIT response requires inspection using the original identity.

## Monitor the right signals

Monitor host/pool liveness, failed readiness checks, query latency, queue pressure,
local worker use, unresolved reservations, suspended runs and growing retained data.
Loom's optional API telemetry is bounded and ephemeral; export/store it in your
host's monitoring system. Workflow events and accounting are durable separately.

For dashboards, scrape `Loom.Telemetry.workflow_prometheus/3` from your own
authenticated endpoint: it reports scoped run, step, local worker and attention
gauges. During an incident, `Loom.set_definition_pause/3` holds new runs of one definition
in a bounded backlog without draining the instance, then releases them at a set rate
on resume; `max_hold_ms` discards runs that would start on stale input. A submission's
own `ttl_ms` does the same per run, for runs held by a definition pause or flow control.
Children of a run admitted before the pause, and the successor a run continues as, are
exempt; a detached spawn starts an independent run, which the pause holds or refuses.
A submission that repeats one accepted before the pause (same command ID and content)
still gets its original receipt, even when the pause rejects new runs, so a client
retrying a lost reply learns that its run exists.

For alerting, configure `notification: %{types: [:run_failed, :run_suspended,
:approval_needed, :budget_blocked], adapter: MyApp.Notifier}`. Each notification
commits with the transition that caused it and is delivered at least once to your
adapter, which forwards it to chat, email or paging and deduplicates on
`notification_id`. `Loom.Notifier.status/1` reports delivered, retried and failed
counts since the owner started; a failed record is kept after `max_attempts`.
Pending notifications hold back workflow archival until they settle. See
[`Loom.Notifier`](../packages/loom_elixir/lib/loom/notifier.ex). For Slack,
PagerDuty, signed webhooks or email without writing an adapter, use
[`Loom.Alerts`](../packages/loom_elixir/README.md#built-in-alert-channels), which
routes by type, definition name and run tags and links each alert to the dashboard.

Unknown executor health, missing measurements and unavailable query panels should
remain unknown. Local slots do not measure remote worker utilization. Event-window
retention does not prune receipts, artifacts or every database table. The host must
plan storage growth and archival rather than assume completed runs are free.

## Authentication and deployment boundaries

The dashboard inherits your Phoenix session and resolver. Authenticate before
mounting it and recheck current authority on reads and commands. Instance-wide
capacity and telemetry access require administrative permissions beyond ordinary
workflow access. Artifact download routes must independently authorize their target.

The demo automatically grants a loopback session and uses synthetic receipt/policy
fixtures. Replace those before exposing it beyond local development. PostgreSQL
credentials, receipt keys and provider tokens never belong in workflow input,
activity, URLs, screenshots or diagnostic dumps.

Legacy Mnesia data is handled only by the pinned [exporter](../tools/legacy_mnesia_export/README.md)
and [offline importer](../tools/postgres_import/README.md). Normal runtime packages
cannot open a legacy directory or run `Loom.Import`.

## Storage lifecycle and controlled restore

[Storage lifecycle](storage-lifecycle.md) documents archive/prune,
account quotas, historical accounting and the restore runbook. The restore profile
requires an independently administered recovery database and a settled checkpoint.
Close every affected namespace before restoring; keep external writers fenced,
reconcile missing calls and counter/fence floors, then restart before reopening.
The settled-checkpoint procedure blocks an active/unresolved checkpoint. The service
recovery extension below adds verified active closeout and bounded archive-object
garbage collection.
The archive file adapter verifies bytes and survives process-level interrupted
publication; hosts still own storage durability and backups.

## Service lifecycle controls

The [service operations runbook](service-operations.md) extends the
settled-checkpoint procedure with explicit active-checkpoint closeout. It also
covers permanent namespace retirement, identity expiry, archive GC, credential
rotation, durable drain, health probes and schema upgrades (current schema 21). Recovery closes
interrupted workflows as cancelled while retaining verified effects and charges;
automatic replay of uncertain effects remains prohibited.
