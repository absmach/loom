# PG-5 native SQL projection checkpoint

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../README.md) and
> [current status and roadmap](../internal/roadmap.md). Original evidence and limits remain below.

Status: implemented and qualified for the inactive native-copy boundary.

This is the third PG-5 checkpoint, following the [offline exporter](pg5-offline-export.md)
and [inactive archive staging](pg5-archive-staging.md). It projects the twelve
schema-9 logical record families and instance sequence counters into core PostgreSQL
schema 8. It does not start an instance, validate host authority or activate a target.

## Operator boundary

After staging the complete, independently verified bundle, explicitly install the
additive private projection extension and run the resumable projection command:

```sh
python3 scripts/import_postgres_bundle.py install-projection
python3 scripts/import_postgres_bundle.py project /protected/bundle \
  --migration-id deployment-migration-1 --expected-sha256 <trusted-manifest-sha256>
python3 scripts/import_postgres_bundle.py projection-status \
  --migration-id deployment-migration-1
```

Use the connection, role and TLS settings in the [operator guide](../../tools/postgres_import/README.md).
The projection command verifies the entire local bundle before writing. Every native
projection chunk checks the trusted manifest hash against the registered target, checks the
staging schema and inactive instance set, and rehashes its source chunk.

A pass runs for each logical table in dependency order, followed by sequence
counters. Each transaction processes at most one existing source chunk (128 rows,
64 MiB maximum). Collection entries belong to their parent transaction. Parents,
children, correction-reference indexes and the phase/chunk receipt commit together.
`--stop-after N` deliberately stops after N phase/chunk boundaries; repeat the same
command without the flag to resume. A lost commit acknowledgement reports
`commit_unknown`; resume compares the committed values instead of assuming rollback.

Replay compares native payload bytes and indexed SQL fields, including every
collection child, without overwriting differences. Foreign keys and explicit
workflow/task checks reject missing or mismatched parent references. Completed
projection counts are checked against receipt totals and the manifest inventory
for each instance. These are structural checks;
full semantic and authority verification remains pending.

## Preservation and supported values

The importer reuses native record projections and collection splitting. Workflow
command receipts and task histories use their schema-7 child tables; oversized
attempt results use bounded field payloads. All decoded native values are preserved,
including opaque identifiers, scope keys, timestamps, signatures and receipt bytes.
Sequence values come from the source manifest and are never allocated during import.
Accounting, correction-reference, retry and reconciliation indexes are derived from
unchanged source records. Paused schedules and uncertain reservations are unchanged.

The standalone decoder bounds input size, parser depth and decoded nodes. It loads
the installed native engine vocabulary plus three fixed dashboard module identities
from the pinned legacy revision, and uses existing atoms. Archive data never creates
atoms or loads host code. A core record containing an unknown host
atom is rejected with `unsupported_archive_atom`. A parent or individual collection
value that cannot fit the native codec is rejected with `unsupported_native_value`.
The archive retains all original bytes; unsupported values are never coerced or
truncated. A later explicit host adapter may extend the supported source contract.

The original checksummed staging SQL and core migrations are unchanged. The
explicit extension installation adds private projection receipts atomically and
updates the staging catalog fingerprint. Runtime access to staging stays denied.

## Remaining PG-5 gates

Every projection progress result retains `state: importing`, `activation_ready: false` and
`semantic_validation: pending`, even when `projection_complete: true`. Completion
means the native copy finished; it is not an activation or verification receipt.

Original legacy import receipts and physical index rows remain in the immutable
archive as provenance. Host tables, helper namespaces, receiver identity and signing
material still require their declared migration adapters. The
[read-only engine preflight](pg5-engine-preflight.md) now adds canonical identity,
protocol, graph and receipt-binding checks. Final host-aware verification must cover
full workflow and attempt relationships, supported enums, signature and authority
bindings, and counter floors; compare public source and target views without runtime
ownership; migrate host state; implement explicit atomic activation; and rehearse
migration and pre-execution rollback. No live deployment is touched by this checkpoint.

## Qualification

```sh
python3 scripts/check_postgres_projection.py --output /tmp/loom-pg5-projection-check
```

The runner uses disposable databases and a real dashboard backup enriched with all
logical record families, opaque NUL/Unicode IDs, a paused schedule, 2,100 retained
task-history entries and an attempt requiring result-field splitting. Its oracle
compares hydrated native SQL records directly with the original Mnesia backup,
independently of the importer decoder. Mnesia is never started by projection.

Passed 2026-09-24: `/tmp/loom-pg5-projection-6/report.json`, source SHA-256
`6221bbe96bf782ca16a7d5dda96c0a666499320af333f68c1c7b929e07b82542`.

Foundation (4 tests), native build, bounded-codec checks and all **24 staging and
projection scenarios** passed. The enriched archive preserved **201 rows across
2 instances**, with exact original-backup/native-SQL equality for all twelve
logical record families. Both staging and projection recovered from a killed VM
and a lost confirmed COMMIT reply: **2 killed writers and 2 withheld replies**.

Interrupted, resumed and concurrent projection preserved collection children,
command receipts, sequence values, accounting/correction indexes, retry fields,
paused schedules and uncertain reservations. Changed native columns and extra
children were detected without repair. Orphan references, unknown host atoms and
oversized native values were rejected. Store and engine ownership remained blocked.
Source fingerprints and backup hashes stayed unchanged; private fixture and
container/volume cleanup passed.

Architecture, Erlang warnings-as-errors compilation, Python syntax and whitespace
checks also passed. Core schema remains 8. No live deployment or paid provider was
used. The full combined release suite was not rerun for this standalone tool
checkpoint; semantic/host verification, activation and the full PG-5 rehearsal
remain open.
