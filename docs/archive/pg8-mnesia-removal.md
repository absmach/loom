# PG-8 Mnesia removal

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../README.md) and
> [current status and roadmap](../internal/roadmap.md). Original evidence and limits remain below.

Status: **complete with targeted validation** on 2026-09-25.
The selected PostgreSQL preview at `http://localhost:4115/loom` has been refreshed.
The user requested that the excessive full regression rerun be stopped; that
interrupted matrix is not claimed as passed.
PG-7 is closed; PG-6 long workload qualification remains deferred, not passed.

## Completion checklist

1. **Isolate legacy migration tooling — complete.** Keep the exporter pinned to
   its supported old runtime/layout, retain immutable synthetic source fixtures,
   and prove offline PostgreSQL import with no Mnesia library available.
2. **Move remaining tests to PostgreSQL — complete.** Convert legacy-backed host, recovery,
   migration and release harnesses without losing scenarios. Historical PG-5
   target tests consume the frozen corpus; exporter/source-restore qualification
   belongs to the pinned old runtime. Keep ETS for explicitly ephemeral tests.
3. **Remove Mnesia runtime implementations — complete.** Delete store/effect/outbox backends,
   legacy live-import entry points and selection branches. Reject unsupported
   configuration clearly. Preserve the reviewed legacy atom vocabulary as data in
   offline tools when its old defining modules disappear.
4. **Remove dependencies and update interfaces — complete.** Remove Mnesia application/release
   declarations from storage, Loom Code and the examples. Update commands, public
   storage/helper contracts, docs and CI for PostgreSQL as the only durable store.
5. **Validate the removal — complete within the narrowed scope.** Targeted storage
   contracts, architecture and formatting pass on the final source. Earlier engine,
   SDK, host, browser, package, recovery and isolated legacy checks passed their
   scenarios. Final projection and semantic gates pass on the final fingerprint.
   The full same-candidate matrix was stopped at the user's request; operating
   checks and a bounded load probe were not repeated. No full-matrix pass is claimed.
6. **Refresh the preview and record completion — complete.** Restart 4115 against
   its existing PostgreSQL database; verify both retained workflows, original
   report/artifact and receipt replay, then update the selected manifest. PG-6's
   deferred workload matrix remains open.

## Step 1 evidence — frozen legacy inputs and independent offline import

The standalone exporter stays outside `apps/`, Mix dependencies and release
output. Its file remains unchanged, SHA-256
`e916aebaa9dcd0f3e3b656d6beb1e6045bedd166526395581254bcfabf92ccbd`.
The schema-9 layout pin remains `adaa9f7c77dd732fc5bd2808b8b987811c61882c`.
The complete legacy-capable fixture runtime is pinned separately to
`75e30560f143f8fb9947a4a4ea5e4ba64604200f`.

`tools/legacy_mnesia_export/generate_fixtures.py` archives that exact revision into
an isolated temporary checkout, copies only dependency caches, compiles the old
Loom sources and creates synthetic backups. It invokes the pinned exporter and
all source-mutator scripts from that checkout, never the live preview or current
source runtime. Reproduction logs remain in `/tmp/loom-pg8-frozen-fixtures`.

The checked-in [corpus](../../tools/legacy_mnesia_export/fixtures/README.md) contains
23 variants and 115 files, about 823 KiB compressed. It includes base, rich
projection, semantic and migration inputs, all existing corruption variants,
source snapshots for future independent comparisons, and public test authority.
Archive SHA-256:
`59e15479668e3883e5d6c8f832a3b6a86a01d5602f5e611b462546b415459592`.
The catalog pins each file and each bundle's separately retained manifest seal.
Fixture authority templates are deliberately expired; tests issue bounded
short-lived declarations using synthetic keys, never deployment credentials.

`scripts/legacy_fixture.py` verifies and unpacks the corpus using Python alone.
The offline SQL entry point starts only driver dependencies. Its decoder loads
code from trusted native module catalogues without loading the store application's
transitional Mnesia dependency. Archive data cannot select code to load or intern
new atoms. Normal runtime application/dependency removal is not part of this step.

Validation:

```sh
python3 scripts/check_frozen_legacy_import.py --output /tmp/loom-pg8-step1-import-2
```

The check passed on source fingerprint
`dd8059872680c8c4e3588ba48fa4723ef530e86add8e3c2c3850e943f08dc3be`:

- All 23 archives pass the production bundle verifier against the catalog seals.
- The isolated OTP view excludes Mnesia. `code:which(mnesia)` returns
  `non_existing`, `code:lib_dir(mnesia)` fails and `application:load(mnesia)` fails.
  The system OTP installation is not modified.
- With that same OTP view, core schema setup, staging/replay, projection/replay,
  semantic preflight, host conversion, final public-view/signature verification,
  activation/replay and pre-execution abort all pass on a disposable PostgreSQL
  database: **2 source instances, 273 source rows, 30 public views**.
- Offline tool modules are absent from native application build output.
- All 21 recorded command steps, including owned container/disk cleanup, pass.
- Python compilation, architecture boundaries and whitespace checks pass.
- The selected preview remains the same process and manifest and returns HTTP 200.

Evidence: `/tmp/loom-pg8-step1-import-2/report.json` and its per-command logs.
An initial run exposed the indirect Mnesia load in the vocabulary path; it failed
projection and cleaned up its owned database. The corrected complete run passes.

## Runtime and harness conversion

The current runtime no longer contains the Mnesia store, host-effects or outbox
backend, native live importer, store converter, or `Loom.Import` SDK module.
`loom_store`, Loom Code and both example releases no longer declare Mnesia.
Instances require explicit storage; legacy and missing selections fail closed.
ETS remains available for explicitly ephemeral use. Dashboard defaults remain
PostgreSQL and its existing receipt-key authority contract is unchanged.

The historical PG-5 target matrices now materialize the sealed corpus. Their
staging, projection, semantic rejection, host conversion, activation, abort,
concurrency, killed-VM and lost-COMMIT checks remain. Projection compares against
native rows captured from the old backup, and migration compares the independently
retained source manifest. No target fixture generates a new Mnesia database.

Native restart/restore scenarios now use disposable PostgreSQL namespaces and
real `pg_dump`/`pg_restore` recovery points. Child VMs receive driver code paths;
restarted assertions use the new owner's handle. The recurring host fixture uses
a SQL acknowledgement barrier and verifies both submission crash windows, receipt
replay, paused schedules and restoration before later changes.

Removed-backend and old schema/live-import tests remain executable through
`check_pinned_legacy.py`: it archives the exact old runtime revision into a private
checkout, compiles it independently and runs the old native tests, exporter and
source-restore checks. This old runtime is never included in current releases.

Development evidence (not a shared final fingerprint):

- `/tmp/loom-pg8-engine-3`: all 188 native scenarios and 37 SDK tests passed;
  the root run correctly rejects source changes made during this development pass.
- `/tmp/loom-pg8-pinned-2/report.json`: 49 legacy native tests, exporter checks and
  source restore passed in the isolated old checkout.
- `/tmp/loom-pg8-removal-import-1/report.json`: offline import passed with the
  Mnesia library unavailable after runtime-module deletion.

`scripts/check_pg8_release.py` remains available for a future full same-candidate
functional, migration, operating and bounded-load rerun. It requires matching
fingerprints and successful cleanup. It was not completed during this closure.

## Closure evidence

Final runtime source SHA-256:
`76a4edff08566433624db617c8e0f4415cf4b3196fcc5cae7415408356f16da0`.
Validation ran from base revision `a61f3522c4e6b2c46af799a29e79def3917eb5a5`
with the implementation present as working-tree changes before the PG-8 commit.

- `/tmp/loom-pg8-targeted/report.json`: architecture boundaries, whitespace,
  storage rejection contracts and formatting for all six Elixir consumers passed.
- `/tmp/loom-pg8-final-1/projection/report.json`: passed on the final fingerprint,
  including independent source comparisons, crash/commit uncertainty and invalid
  archive rejection; owned database cleanup passed.
- `/tmp/loom-pg8-final-1/semantics/report.json`: passed on the final fingerprint,
  including all 14 checksum-valid corruption variants and read-only verification;
  owned database cleanup passed.
- `/tmp/loom-pg8-final-1/report.json`: **interrupted, not passed**, during migration
  at the user's request to stop the excessive full rerun. The migration child
  records successful owned-database cleanup. Earlier development reports that
  reject source changes remain failures at the root; their individual passed
  scenarios are supporting evidence, not a shared-candidate qualification.
- `/tmp/loom-pg8-dashboard-1`: host lifecycle/recovery, recurring schedule crash
  windows and restore, browser, fresh package/release absence checks, 138 host
  tests (2 excluded), and retention passed individually before its source-change
  rejection. These complement the engine and pinned legacy evidence above.

Preview evidence: `/tmp/loom-pg8-preview-3el5xl9i/report.json`.
The selected manifest `/tmp/loom-dashboard-current-preview.json` records PID
`3294272`, the final source fingerprint, working-tree changes and targeted
qualification scope. It points to the same PostgreSQL database and receipt-key
files as before the refresh. Both retained workflows (one completed, one failed)
were preserved. Hashes of rows in all eight checked engine/host tables match
before and after restart and replay. The original SDK snapshot, attempt report,
effect receipt, submission acknowledgement and approval receipt remain exact.
Browser checks passed for desktop/mobile layout, reload, missing-route response,
report history and downloaded artifact; no browser or HTTP errors occurred.
Artifact SHA-256 remains
`05e949054b205e31a1c52bcc14575da134b91d23af39a6a7ad2a1355cf2de379`.

The refresh preflight detected the additional workflow before stopping the old
host. Its retained verifier copies in the evidence directory therefore compare
both current workflows across restart while replaying the original smoke identity.
The old Mnesia preview directory remains preserved and was not restarted.

PG-6's exact D4 matrix, 1k/10k/100k tiers and three one-hour soaks remain deferred.
No new operating/backup suite or bounded workload probe is claimed by this closure.
