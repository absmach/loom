# Inactive PostgreSQL archive staging

This offline administration tool stages a [verified schema-9 export](../legacy_mnesia_export/README.md)
in a fresh PostgreSQL database. It registers all source instances as `importing`,
then commits bounded archive rows and their chunk receipts atomically. Repeating
the same migration resumes safely; different content cannot overwrite it.

This is the second PG-5 checkpoint. Archive bytes are preserved in admin-only
staging tables. They are **not yet projected into native workflow/business tables**.
Semantic validation, host-state conversion, verification and explicit activation
remain separate checkpoints. Every progress response says `activation_ready: false`.
The tool offers no activate, reset, overwrite or source-delete command.

## Prepare and stage

Use a fresh database on the qualified PostgreSQL profile. Explicitly install Loom
schema **8** with `Loom.Postgres.migrate/1` and grant the separate runtime role using
`Loom.Postgres.grant_runtime/2`, as described in the
[PostgreSQL guide](../../examples/postgres/README.md). Build the repository's native
SQL driver modules, then provide migration-role credentials through the environment:

```sh
rebar3 compile
export LOOM_IMPORT_HOST=127.0.0.1
export LOOM_IMPORT_PORT=5432
export LOOM_IMPORT_DATABASE=loom_migration_target
export LOOM_IMPORT_USERNAME=loom_migrator
export LOOM_IMPORT_PASSWORD='<migration password>'
export LOOM_IMPORT_TLS=local # only for loopback fixtures; default is verify

python3 scripts/import_postgres_bundle.py install
python3 scripts/import_postgres_bundle.py stage /protected/bundle \
  --migration-id deployment-migration-1 --expected-sha256 <trusted-manifest-sha256>
python3 scripts/import_postgres_bundle.py status --migration-id deployment-migration-1
```

Use verified TLS for remote hosts. `LOOM_IMPORT_CA` optionally selects a trusted
CA file. `LOOM_IMPORT_BUILD_PATH` may select a prepared native `lib` directory;
defaults to `_build/default/lib`. The standalone tool loads only the storage/driver
dependencies and never starts Mnesia, a host, workers or workflow ownership.
Credentials are not command arguments and driver crash reports are suppressed.
Errors expose only sanitized allowlisted codes.

`install` explicitly creates the independent `loom_stage` schema. It does not
apply core migrations or alter their checksummed files. The staging schema has its
own version, SQL checksum and structural fingerprint. Only its owner may use it;
PUBLIC and runtime access are absent, and unexpected non-owner grants fail checks.
Normal runtime grants on `loom` do not include `loom_stage`.

The first registration locks the core tables, rejects any existing workflow,
instance, helper namespace or import data, and rejects unrelated application tables or sequences, then atomically binds one migration ID
and manifest to the target database. All instance registrations and initial
`loom.import_receipts` commit together. No default controls or counters are created.
An already registered target accepts only the identical ID and manifest bytes.

## Resume and inspect

The `stage` command verifies the entire local bundle against its independently
retained manifest SHA-256 before any target mutation, including on resume. It then
replays source chunks from the start. The native adapter independently checks each
chunk's hash/size against the immutable registered manifest. Existing receipts
cause bounded byte/count verification of their rows, rather than duplicate writes
or silent repair. Registration and chunk writers serialize in SQL.

For a deliberate checkpoint, add `--stop-after 1` to stop after the first source
chunk, or `--stop-after 0` to register only. Run the same command without that flag
to resume. A partially staged target remains inactive. Completed staging also
remains inactive; completing an archive transfer is not authorization to execute.

Status returns committed chunk, row and byte counts, expected totals, and the
`importing` state. It is a progress view, not semantic verification. Native store
and engine startup reject every imported instance, leaving owner epochs at zero.

If a COMMIT reply is lost, the tool reports `commit_unknown`. Preserve both source
and target, inspect status, then resume with the same migration ID and trusted
manifest. Never change the ID, discard receipts or assume an unacknowledged write
failed. A failure before commit leaves neither that chunk's rows nor its receipt.
No database error automatically retries a transaction or activates an instance.

## Bounds and remaining work

The archive's limits apply: at most 128 rows per chunk, at most 64 MiB per chunk,
8 MiB manifest, 100,000 chunks and 4,096 source instances. Rows stay in their tagged
archive representation, including original physical table names and host values;
no archive atom is interned. The staging tool is outside shipped runtime packages.

The private schema is a staging area. The next checkpoint must build native SQL
projections, preserve original import provenance and helper/host identities,
validate references and signatures, compare source/target public views, and require
all declared host migrations before explicit atomic activation. Raw archive transfer
does not settle uncertain outbox claims or renew deadlines and attempt limits.
The original backup/export remains authoritative until the later cutover procedure.

## Qualification

```sh
python3 scripts/check_postgres_staging.py --output /tmp/loom-pg5-staging-check
```

The runner creates only disposable databases and source fixtures. It checks
concurrent registration/replay, a killed VM inside a chunk transaction, a lost
confirmed COMMIT reply, exact retained bytes, blocked execution ownership, private
runtime grants, conflict/nonempty-target rejection, schema drift and corrupt staged
rows. See the [checkpoint record](../../docs/internal/pg5-archive-staging.md).
