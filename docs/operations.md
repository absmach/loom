# Operating a Loom host

Loom is a library inside your host application. Operate that application's release,
PostgreSQL database, workers and external storage as one system. The demo preview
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
primary with durable settings. High availability, replicas, transaction-mode proxies,
large capacity tiers and production recovery-time commitments are not established
by the current development qualification.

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

Current core schema is 9. Older binaries may reject a newer schema. Recover forward
with a compatible binary; do not silently switch to another backend or regenerate
keys to make startup succeed. The [database reference](../examples/postgres/README.md)
and [configuration guide](configuration.md) describe connection and schema checks.

For a Mix release, build from the host project with `MIX_ENV=prod mix release` after
resolving dependencies. Your host owns release startup and runtime configuration.
There is no root Rebar release or generic Loom daemon to start. Run administrative
setup without starting workflow execution, then launch the configured host release.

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

Logical restore, physical restore, PITR and outage drills have recorded small-fixture
evidence in the [operating runbook](internal/postgres-operations.md). Its timings
are measurements of those fixtures, not a recovery-time promise for your dataset.
Choose and rehearse your own backup method and recovery point based on actual data.
Do not copy a running PostgreSQL data directory as an ad hoc logical backup.

## Recovering interrupted work

When a PostgreSQL owner or pool is lost, the host must stop dependent work. The
SDK's PostgreSQL children are temporary so an automatic restart loop does not
silently reacquire ownership and dispatch again. Investigate the database and
explicitly restart the host once connectivity and authority are restored.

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

## Monitor the right signals

Monitor host/pool liveness, failed readiness checks, query latency, queue pressure,
local worker use, unresolved reservations, suspended runs and growing retained data.
Loom's optional API telemetry is bounded and ephemeral; export/store it in your
host's monitoring system. Workflow events and accounting are durable separately.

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

[Storage lifecycle](storage-lifecycle.md) documents schema-13 archive/prune,
account quotas, historical accounting and the restore runbook. The restore profile
requires an independently administered recovery database and a settled checkpoint.
Close every affected namespace before restoring; keep external writers fenced,
reconcile missing calls and counter/fence floors, then restart before reopening.
This original S5 procedure blocks an active/unresolved checkpoint. The S6 extension
below adds verified active closeout and bounded archive-object garbage collection.
The archive file adapter verifies bytes and survives process-level interrupted
publication; hosts still own storage durability and backups.

## Single-owner service operations (S6)

The [service operations runbook](service-operations.md) extends the original S5
settled-checkpoint procedure with explicit active-checkpoint closeout. It also
covers permanent namespace retirement, identity expiry, archive GC, credential
rotation, durable drain, health probes and schema 14 upgrades. Recovery closes
interrupted workflows as cancelled while retaining verified effects and charges;
automatic replay of uncertain effects remains prohibited.
