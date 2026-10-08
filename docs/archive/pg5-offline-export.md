# PG-5: pinned offline export checkpoint

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../README.md) and
> [current status and roadmap](../internal/roadmap.md). Original evidence and limits remain below.

**Status:** implemented and qualified. PG-5 remains
open for native SQL projections, semantic verification, host-state migration,
activation and rollback rehearsal. [Resumable archive staging](pg5-archive-staging.md)
is now implemented and qualified.

The [standalone exporter](../../tools/legacy_mnesia_export/README.md) reads a full
trusted Mnesia schema-9 backup through OTP's `read_only` traversal. It starts no
Mnesia/host application and performs no source writes. Its schema contract is
pinned to `adaa9f7c77dd732fc5bd2808b8b987811c61882c`; the exporter source digest is
also retained in every manifest. It lives outside the shipped runtime packages.

The manifest inventories all physical tables, their full definitions and counts,
all scoped instances, logical tables, scopes, counters, and declared host-table
migration obligations. Unknown nonempty tables and historical standalone records
are rejected. Schema/layout mismatches, missing readiness markers, low counter
floors and executable/unrepresentable values cannot produce a sealed export.

The bounded archive codec preserves original physical rows including accumulated
histories larger than SQL's row limit. It retains binary/atom key distinctions,
NULs, integers, floats, tuples and host metadata without using executable ETF in
the bundle. Ordered chunks and the entire stream are checksummed; the manifest
seal is written last. A separately retained manifest digest anchors verification.

The independent Python verifier needs neither Mnesia nor native engine code. It
checks archive integrity, shape and inventory without creating atoms. Disk-backed
duplicate detection bounds memory independently of total retained history.
Successful verification explicitly does not authorize activation or establish
workflow relationship/signature validity; those checks belong to the SQL importer.

## Qualification

```sh
python3 scripts/check_legacy_export.py --output /tmp/loom-pg5-export-check
```

The test uses the existing full-backup dashboard fixture, which retains two
instances, completed/cancelled/suspended workflows, command receipts, corrected
attempt reports, uncertain reservations, host drafts/receipts/fences and fixture
authority. An independent Erlang test decoder compares all exported source rows
and schema definitions exactly. A second fixture adds atom/binary keys, null and
undefined, NUL/non-UTF8 bytes, tuples, large metadata integers and a 5 MiB value.

Negative scenarios include old schema, bad physical/logical layouts, wrong
namespaces, orphan counters, low counters, missing index readiness, undeclared or
missing host tables, executable values, duplicate primary keys, corrupt backups,
wrong trusted digest, missing/corrupt chunks or manifest, incomplete sealing,
symlinks, extra files, unknown tags and excessive nesting. Repeat export must be
byte-identical; source hashes must remain unchanged. Temporary private fixture
backups and bundles are removed after the check.

Passed 2026-09-24: `/tmp/loom-pg5-export-4/report.json`, source SHA-256
`574fe70603187a6b0c39f85afed8c041260103ddf1a63777742a5def42649a59`.
Exporter SHA-256: `e916aebaa9dcd0f3e3b656d6beb1e6045bedd166526395581254bcfabf92ccbd`.

The baseline round trip preserved **190 rows across 11 tables and two instances**,
with four declared host migration obligations and two chunks. Repeat export was
byte-identical. All 42 recorded setup/qualification steps passed, including
both exact round trips, lossless large values, rejection cases, unchanged-source
checks and temporary fixture cleanup. Architecture, Python syntax and whitespace
checks passed. The full combined release suite was not rerun for this standalone
tooling checkpoint; its runner now includes the export gate.

## Next checkpoint

The [admin-only PostgreSQL archive stager](pg5-archive-staging.md) now registers
inactive targets, commits bounded archive rows and chunk receipts together, and
qualifies interruption/replay and conflict rejection. The
[native SQL projection checkpoint](pg5-native-projection.md) adds bounded native
copying and exact preservation checks. Complete relationship and public-view verification, checked host
migrations and explicit atomic activation remain. Full migration and pre-execution
rollback rehearsal remain open.

No live preview or existing deployment was read, exported, migrated or activated
by this checkpoint. The full PG-5 acceptance gate remains open. This does not
qualify backup/restore or host power loss on PostgreSQL; those remain PG-6.
