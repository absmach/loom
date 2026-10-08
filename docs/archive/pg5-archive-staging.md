# PG-5: resumable inactive-target archive staging

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../README.md) and
> [current status and roadmap](../internal/roadmap.md). Original evidence and limits remain below.

**Status:** implemented and qualified. PG-5 remains
open for native SQL projections, semantic verification, host migration, activation
and rollback rehearsal.

The [administration tool](../../tools/postgres_import/README.md) stages the
[pinned legacy export](pg5-offline-export.md) in a fresh PostgreSQL database. An
explicitly installed, independently versioned `loom_stage` schema holds the exact
manifest, tagged source rows and chunk receipts. The core runtime schema remains
version 8. The tool is outside shipped runtime packages and never starts Mnesia.

## Transaction and ownership boundary

- Registration rejects existing core data and unrelated application tables or sequences. It locks the core tables
  and atomically creates the immutable bundle binding, all source instance rows
  with activation `importing`, and their initial migration receipts.
- Each chunk's rows and receipt commit in the same transaction. Manifest-bound
  digest, byte and row counts are checked before writing. Concurrent calls serialize;
  same-content replay verifies retained rows instead of writing duplicates.
- Connection cleanup handles caller loss; PostgreSQL transaction deadlines bound
  abandoned work. Lost COMMIT acknowledgement returns `commit_unknown`, resolved
  by explicit same-identity replay. No transaction silently retries or activates.
- Runtime credentials cannot access archive tables. Staging schema ownership,
  non-owner grants, migration checksum and structural fingerprint are checked.
- Existing native ownership gating refuses `importing` instances. Partial and fully
  transferred archives cannot start workflows or initialize default controls.

Staged source bytes remain opaque tagged archive records. This checkpoint does
not populate native workflow/business tables, verify every workflow relationship
or signature, settle effects, convert host state or expose activation. Status is
committed transfer progress and always reports `activation_ready: false`.

## Qualification

```sh
python3 scripts/check_postgres_staging.py --output /tmp/loom-pg5-staging-check
```

The disposable runner exports the real two-instance dashboard backup fixture and
uses separate fresh and nonempty target databases. It verifies:

- Missing staging schema fails without automatic installation; repeated explicit
  installation is safe; runtime access and unexpected grants are rejected.
- Concurrent registration yields one identical result and registers all namespaces.
- A test-only SQL barrier pauses insertion after the first row of a chunk. Killing
  the importer VM rolls back both its row writes and receipt. A new VM resumes.
- A protocol proxy observes a successful COMMIT then withholds its reply. The
  caller reports unknown durability; replay recovers the committed receipt once.
- Interrupted and complete targets reject native store and engine ownership for
  both source instances, with zero initialized workflows, controls or counters.
- Every staged byte matches the source chunks. Concurrent same-content replay
  preserves counts. Changed ID, manifest or chunk content and unrelated nonempty
  targets fail. Altered schema or retained staged rows cannot be accepted silently.
- Original source backup hashes remain unchanged; private fixtures and disposable
  containers/volumes are cleaned up. The main release runner includes this gate.

Passed 2026-09-24: `/tmp/loom-pg5-staging-6/report.json`, source SHA-256
`03d2d9e2cf8d949dde6b69c4b3b59e1c65dd1c7597bcfd2d9f1bdd8182be0e22`.

Foundation (4 tests), native build and all **13 staging scenarios** passed.
The real fixture staged **190 rows from 2 instances** with byte-exact comparison.
One importer VM was killed inside a chunk transaction; one confirmed COMMIT reply
was withheld. Both recovered through stable-identity resume without duplicate rows
or activation. Source hashes, temporary fixture cleanup and container/volume
cleanup passed. Erlang warnings-as-errors compilation, Python syntax, CLI help,
architecture and whitespace checks also passed. The full combined release suite
was not rerun for this standalone administration checkpoint.

## Next checkpoint

The [native SQL projection checkpoint](pg5-native-projection.md) now implements
bounded transactions, native collection preservation and exact replay checks.
Complete semantic validation must still cover ownership relationships, canonical identities,
receipts/signatures, counter floors and all retained accounting/control/schedule
state. Add checked host-state migrations, read-only source/target comparison and
explicit atomic activation only after complete verification. Full PG-5 migration
and pre-execution rollback rehearsal remain open; no live deployment is changed.
