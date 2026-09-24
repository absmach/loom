# Inactive PostgreSQL archive staging

This offline administration tool stages a [verified schema-9 export](../legacy_mnesia_export/README.md)
in a fresh PostgreSQL database. It registers all source instances as `importing`,
then commits bounded archive rows and their chunk receipts atomically. Repeating
the same migration resumes safely; different content cannot overwrite it.

Archive staging is the second PG-5 checkpoint. Archive bytes are preserved in
admin-only staging tables. The separate `project` command below implements the
third checkpoint: copying native workflow records into the inactive target.
Semantic validation, host-state conversion, verification and explicit activation
remain separate checkpoints. Every progress response says `activation_ready: false`.
The tool offers no activate, reset, overwrite or source-delete command.

## Prepare and stage

Use a fresh database on the qualified PostgreSQL profile. Explicitly install Loom
schema **9** with `Loom.Postgres.migrate/1` and grant the separate runtime role using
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

The private schema preserves the archive and projection receipts. Remaining
checkpoints must validate original import provenance and helper/host identities,
validate full relationships and signatures, compare source/target public views, and require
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

## Native projection checkpoint

After complete staging, explicitly install the private projection extension:

```sh
python3 scripts/import_postgres_bundle.py install-projection
python3 scripts/import_postgres_bundle.py project /protected/bundle \
  --migration-id deployment-migration-1 --expected-sha256 <trusted-manifest-sha256>
python3 scripts/import_postgres_bundle.py projection-status --migration-id deployment-migration-1
```

Projection copies the twelve logical record families, native collection children,
derived accounting/recovery fields and sequence counters in bounded, resumable
transactions. `project --stop-after N` stops at a phase/chunk boundary. Resume with
the identical bundle and migration ID; existing native values and children are
verified rather than overwritten. `corrupt_projection` requires investigation;
there is no automatic repair or reset. A lost acknowledgement reports
`commit_unknown`, with the same inspect-and-resume procedure as archive staging.

The pinned dashboard module identities are included as fixed vocabulary data;
custom host atoms within core records and individual values outside native codec
bounds are explicitly rejected. Original import receipts, physical index records
and host rows remain preserved in the archive. `projection_complete` indicates a
completed copy only: semantic validation, host migration and activation remain
pending. See the [projection checkpoint](../../docs/internal/pg5-native-projection.md)
for preservation rules and qualification.


## Read-only engine preflight

```sh
python3 scripts/import_postgres_bundle.py verify /protected/bundle \
  --migration-id deployment-migration-1 --expected-sha256 <trusted-manifest-sha256>
```

After complete projection, this command re-verifies the bundle and checks each
source chunk in a bounded read-only SQL snapshot. It compares retained native data
and checks canonical identities/digests, graph and result bindings, controls,
schedules, report receipts, original import provenance and counter floors. No
instance, host callback, repair write or verification/activation receipt is created.

A passing `engine_preflight` remains `importing`, with `activation_ready: false`.
Host receipt authenticity/current authority and public-view comparison remain
explicitly pending. Chunks use separate snapshots: quiesce all administrative
writers and re-run after any target change. This diagnostic is not an activation
token or a substitute for the later final atomic verification gate. See the
[preflight checkpoint](../../docs/internal/pg5-engine-preflight.md) for exact limits.


## Host migration, final verification and activation

The reviewed `dashboard-v1` adapter adds `install-completion`, `host`,
`verify-final`, `activate`, `completion-status`, and pre-execution `abort`.
These require a separate trusted host authority snapshot and retain explicit
host-state obligations. Final activation re-verifies the whole frozen target;
passing the earlier per-chunk `verify` command never authorizes it.

See the [complete procedure, authority format and supported limits](../../docs/internal/pg5-migration-rehearsal.md).
The completion gate is bounded to 10,000 archive rows / 64 MiB, rejects unsupported
host namespaces and external state, and requires paused schedules. No owner or
worker is started by these administration commands. A custom host requires its
own reviewed migration adapter; declaring a table in the exporter is insufficient.

## PG-8: no Mnesia dependency in offline import

The SQL entry point now starts only its driver dependencies. Its archive decoder
reads trusted native module catalogues without loading host applications. No module name comes from archive data, no host
callback is invoked, and no runtime workflow owner starts.

The [frozen synthetic corpus](../legacy_mnesia_export/fixtures/README.md) preserves
legacy inputs independently of the current source runtime. Verify the entire
offline import boundary with:

```sh
python3 scripts/check_frozen_legacy_import.py --output /tmp/loom-pg8-frozen-check
```

This checks the importer with the Mnesia module and application unavailable.
Current runtime releases also exclude Mnesia. The complete PG-8 runner adds the
frozen projection, semantic-corruption and activation/recovery matrices:

```sh
python3 scripts/check_pg8_release.py --output /tmp/loom-pg8-release-check
```

Exporter and legacy source-restore checks run only in the separately pinned old
checkout through `scripts/check_pinned_legacy.py`. Current target tests never
create a Mnesia source database.
