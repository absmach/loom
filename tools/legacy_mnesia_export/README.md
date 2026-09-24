# Pinned legacy Mnesia exporter

This standalone Erlang/OTP 29 escript reads a **trusted full backup** of a stopped,
quiescent scoped Mnesia schema-9 deployment. It does not start Mnesia, load Loom,
open a database directory, migrate source tables or connect to PostgreSQL. The
source layout is pinned to Loom revision
`adaa9f7c77dd732fc5bd2808b8b987811c61882c`. Keep this tool with that legacy runtime
when Mnesia is eventually removed from normal Loom packages.

This is the first PG-5 checkpoint. It produces a verifiable migration input.
It does not import, validate every workflow relationship, activate a target or
establish that a live deployment is ready for cutover.

## Export a backup

Follow the [offline source procedure](../../docs/internal/design/postgresql-transition.md#source-support-and-export):
stop every writer, account for external workers, retain matching host state and
artifacts, and create/verify a complete backup with the pinned legacy release.
Older Mnesia layouts need their compatible upgrade procedure in an isolated clone
first. Historical nonempty standalone tables are rejected by this exporter.

The third argument declares every nonempty host-owned table and the migration
contract responsible for it. This records an unresolved requirement; it does not
approve or execute that migration. Example for the dashboard restore fixture:

```json
{
  "dashboard_host_drafts": "dashboard-fixture-v1",
  "dashboard_host_effect_receipts": "dashboard-fixture-v1",
  "dashboard_host_remote_submissions": "dashboard-fixture-v1",
  "restore_fixture_host_settings": "dashboard-fixture-v1"
}
```

```sh
escript tools/legacy_mnesia_export/export.escript \
  /protected/source.backup /protected/new-bundle /protected/host-tables.json
python3 scripts/legacy_bundle.py /protected/new-bundle \
  --expected-sha256 <manifest-hash-recorded-at-export>
```

The destination must not exist. Its directory is mode 0700 and its files are mode
0600. Existing output is never overwritten. On failure an incomplete directory
may remain; it cannot pass verification without a valid final seal. Exporting the
same backup with the same tool and declarations produces the same bundle bytes.
The original backup is hashed before and after traversal and is never rewritten.

Retain the printed manifest SHA-256 independently in the trusted migration record.
Verification requires that value, not a hash obtained from an untrusted bundle.
The seal detects incomplete output; checksums alone do not authenticate a sender.
Treat the backup and bundle as private database material: they include payloads,
receipts, fixture authority and any declared host secrets. Routine output contains
only digests, counts and sanitized rejection codes. OTP's backup decoder accepts
trusted Erlang backup terms; this tool is not a sandbox for arbitrary uploads.

## Bundle format v1

`manifest.json` identifies `loom-mnesia-export-v1`, Mnesia schema 9, the pinned
legacy revision, exporter/source SHA-256 digests, physical table definitions and
classifications, instance counters, logical-table counts, trusted scopes, required
host migrations, ordered chunk descriptors and a whole-content SHA-256.
`manifest.sha256` contains its exact SHA-256 and is written last. Each file is
synced before completion; a failed/interrupted export must be verified or rerun
into a new destination. The original backup remains the recovery artifact.

`chunk-000000.jsonl`, etc. contain one original physical backup tuple per line:
`["loom-legacy-term-v1", tagged_term]`. Backup tuples use physical table names;
the manifest retains each table's native record name, attributes, type and full
schema definition. No row or index is silently omitted. Empty unsupported tables
are inventoried; a nonempty unsupported table blocks export. Reserved `loom_*`
tables cannot be reclassified as arbitrary host data.

Tagged terms preserve distinctions between atoms (`a`), base64 binaries (`b`),
safe integers (`i`), decimal large integers (`z`), decimal floats (`f`), tuples
(`t`), lists (`l`) and maps (`m`, a list of tagged key/value tuples). The separate
archive codec preserves large Mnesia metadata integers and accumulated records
that exceed SQL's per-row bound. It rejects PIDs, references, ports, functions,
improper lists and unsupported terms. The Python reader validates tags without
creating atoms, importing modules or executing stored values. A future SQL
importer must validate its own codec bounds and split accumulated histories.

## Bounds and verification boundary

- At most 1,024 physical tables, 4,096 instances and 8,192 distinct instance/scope
  pairs; each instance ID is 1–256 bytes.
- Chunks contain at most 128 rows, target 8 MiB, and allow one larger row up to
  64 MiB. No row is split. At most 100,000 chunks and an 8 MiB manifest.
- Each tagged value has maximum depth 64 and 4,000,000 nodes. Large integer decimal
  strings are bounded to 1,024 characters. Schema definitions are bounded to
  1 MiB of native external size per table.
- Disk-resident `set` and `ordered_set` tables are supported. Other layouts fail.
  The whole backup is not loaded into memory; OTP reads its backup batches, the
  exporter buffers one bounded chunk, and the verifier reads one bounded line.
  Duplicate primary keys are tracked in a temporary on-disk SQLite table.

The verifier checks the trusted manifest digest, seal, exact file inventory,
chunk/whole-content hashes, row counts, table/record layouts, scoped-key identity,
logical counts, scopes, schema markers, index readiness and counter floors. It
rejects symlinks, duplicate primary keys and unsupported tags. Its result always
reports `activation_ready: false`: workflow/attempt relationships, signatures,
SQL projections, host migration completion and activation are separate PG-5 work.

## Reproduce qualification

```sh
python3 scripts/check_legacy_export.py --output /tmp/loom-pg5-export-check
```

The runner creates a disposable two-instance dashboard backup, verifies every
exported value against the source with an independent test decoder, exercises
lossless binary/atom/NUL/large values, and rejects malformed sources and bundles.
It deletes private fixture backups and bundles, retaining only logs, counts and
digests. See the [checkpoint evidence](../../docs/internal/pg5-offline-export.md).

## PG-8 offline boundary

The exporter remains standalone and byte-pinned by the
[frozen synthetic corpus catalog](fixtures/catalog.json). Its OTP 29/Mnesia backup
reader belongs with the old runtime, outside `apps/`, Mix dependencies and normal
release output. Regeneration now has an explicit isolated old-checkout command:

```sh
python3 tools/legacy_mnesia_export/generate_fixtures.py --output /tmp/new-legacy-fixtures
```

The immutable runtime pin is `75e30560f143f8fb9947a4a4ea5e4ba64604200f`; the export
layout pin above remains unchanged. See [the corpus instructions](fixtures/README.md)
for provenance, public test-key handling and the Mnesia-free importer check.
The historical exporter qualification command above still needs a legacy-capable
runtime; it is not a dependency of the new frozen-input check.
