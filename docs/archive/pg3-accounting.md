# PG-3 accounting and correction receipt queries

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../README.md) and
> [current status and roadmap](../internal/roadmap.md). Original evidence and limits remain below.

**Historical slice record.** The later [PG-3 qualification](pg3-qualification.md)
consolidates the final acceptance, schema 7, transaction/error audit and evidence.
Remaining-gate statements below describe this slice's original checkpoint.

This slice replaces whole-attempt payload reads for budget admission, outstanding
reservation admission and correction-receipt reuse checks. It also pages legacy
cost-ledger reconstruction. The later [pending-work slice](pg3-pending-work.md)
covers retry/reconciliation discovery. PG-3 stays open for
the remaining transaction/failure/fresh-VM audit; this is not a dashboard cutover.

## Implementation

Schema **5** adds `charge_microunits` and `capacity_held` to attempts. Every store
write updates these fields with the original attempt payload in the same fenced
transaction. `NULL` charge means unknown history, not zero. Denied admission,
undispatched operations, verified settlements, overruns, corrections and unresolved
legacy attempts use the existing accounting rules, now shared by core and store.

Budget admission reads exact instance/workflow sums plus an unknown-history flag
from typed SQL columns in its admission transaction. PostgreSQL numeric SUM is
returned as decimal text and converted to an Erlang integer: the aggregate can
exceed a signed 64-bit integer without overflow or float rounding. Capacity
admission counts the complete held set through a partial index. Neither path uses
a page limit to manufacture a lower total. Normal transaction/statement timeouts
still fail the operation rather than accepting a partial result.

Correction references are indexed by instance, receipt bytes and attempt. They are
maintained with the attempt and removed when the attempt is deleted. Receipt
lookup uses SQL EXISTS. Admission and correction commands retain existing instance
writer serialization, authorization, expected revisions, replay receipts and the
32-correction cap. The table deliberately permits multiple attempts with the same
reference to preserve existing low-level retained data; public correction commands
atomically reject any prior reuse, including across different workflows.

Cost reconstruction reads keyset pages of 128 entries inside one coherent read
transaction, preserving original numeric values and entry order. Only the existing
per-workflow totals remain in the capacity manager; the full ledger is no longer
materialized in the application. This does not remove the existing per-workflow
cost-map memory requirement.

The accounting indexes avoid decoding unrelated payloads, but exact SUM still
visits the instance's relevant index entries, and startup still traverses the cost
ledger. These are not constant-time counters or a retained-history performance
claim. The fixed PG-6 workload and recovery limits remain unchanged.

## Explicit upgrade

Migration `0005_accounting.sql` and its versioned `loom_pg_accounting_v5` backfill
run inside the migrator's single transaction. The attempts table stays write-locked
through backfill, so use the existing explicit maintenance procedure. Backfill
reads 128 rows per page, projects every existing attempt, installs receipt rows and
then makes `capacity_held` mandatory. A malformed required payload aborts the whole
migration, including the new schema objects and version receipt. Retrying after
repair starts from the unchanged schema-4 data. Runtime startup never runs it.

The backfill reads only the accounting fields from the version-1 tagged envelope.
It neither rewrites payload bytes nor interns host atoms, so unrelated host values
do not require loading a host application in the migration VM. The full fresh-VM
workflow codec/recovery audit remains a separate open PG-3 requirement. Previous
migration files/checksums, IDs, counters and signed evidence remain unchanged.

## Verification and reproduction

```sh
python3 scripts/check_postgres_engine.py --output /tmp/loom-pg3-accounting-check
```

Use a fresh output directory with the pinned Docker/PostgreSQL and Erlang/Elixir
prerequisites. The runner uses only disposable databases and no model providers.

Coverage includes explicit native accounting expectations, unknown history,
settlements/corrections, binary receipt identities, instance isolation, aggregate
sums beyond bigint, atomic rollback, overwrite/delete receipt maintenance, paged
cost totals, index eligibility, a multi-page schema-4 upgrade with unknown host
atoms, and rollback after a malformed row on a later backfill page. The existing
native admission races and usage tests run against PostgreSQL; a new cross-workflow
race authorizes two corrections sharing one receipt and requires exactly one to
succeed. Index-plan tests establish eligibility, not throughput.

## Database qualification

`/tmp/loom-pg3-accounting-2/report.json` passed against base `b0899b6`, source
SHA-256 `c5fbf2f78a29e692180a8da72275f933fcdbdf0fe62166b568a708f83c1e6bfd`.
Foundation, store/accounting and engine checks passed, including one deliberately
lost COMMIT reply. The seven-module native suite passed **175 tests** and recorded
**167 PostgreSQL instance starts**. All **39 SDK tests** passed. Explicit
Mnesia/direct ETS fixtures in the suites keep their original backends.

`/tmp/loom-pg3-accounting-1` retains the earlier failed development run: SQL checks
passed, but a new memory fixture called a nonexistent cleanup facade. That fixture
was corrected; the failed run is not counted as qualification. Two older synthetic
accounting fixtures now supply correction receipt identities like real reports.
SQL constraints, the accounting rules and production deadlines were not relaxed.

The same source passed all **29** existing release stages in
`/tmp/loom-pg3-accounting-release/report.json`: **575 suite tests**, two fresh
consumer tests, recovery/restore, packaging/releases and browser validation
(89.30 seconds). `/tmp/loom-pg3-accounting-results.json` joins both reports. The
release regression uses its established Mnesia/ETS host profile; it does not
qualify a PostgreSQL dashboard cutover. Python syntax, changed document links
and diff checks pass. No live data was migrated or seeded, and no provider was called.
