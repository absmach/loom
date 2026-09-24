# PG-8 Mnesia removal

Status: **step 1 complete** on 2026-09-24. The selected PostgreSQL preview remains
running unchanged at `http://localhost:4115/loom`, PID 2843380. Step 2 is next.
PG-7 is closed; PG-6 long workload qualification remains deferred, not passed.

## Sequential checkpoints

1. **Isolate legacy migration tooling — complete.** Keep the exporter pinned to
   its supported old runtime/layout, retain immutable synthetic source fixtures,
   and prove offline PostgreSQL import with no Mnesia library available.
2. **Move remaining tests to PostgreSQL.** Convert legacy-backed host, recovery,
   migration and release harnesses without losing scenarios. Historical PG-5
   target tests consume the frozen corpus; exporter/source-restore qualification
   belongs to the pinned old runtime. Keep ETS for explicitly ephemeral tests.
3. **Remove Mnesia runtime implementations.** Delete store/effect/outbox backends,
   legacy live-import entry points and selection branches. Reject unsupported
   configuration clearly. Preserve the reviewed legacy atom vocabulary as data in
   offline tools when its old defining modules disappear.
4. **Remove dependencies and update interfaces.** Remove Mnesia application/release
   declarations from storage, Loom Code and the examples. Update commands, public
   storage/helper contracts, docs and CI for PostgreSQL as the only durable store.
5. **Qualify the final candidate.** Functional and operating checks cover engine,
   SDK, helpers, hosts, fresh packages/releases, browser, backup/restore, ownership,
   outages and commit uncertainty. Check that packages contain no Mnesia application
   and create no Mnesia directory. Record bounded workload evidence and leave the
   previously deferred long tiers explicit.
6. **Refresh the preview and record completion.** Restart 4115 against its existing
   PostgreSQL database with the qualified code; verify retained workflow/report/
   receipt replay and update the manifest. Record PG-8 completion without treating
   the still-deferred PG-6 workload matrix as passed.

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

## Boundary for step 2

The historical `check_legacy_export.py`, `postgres_staging_fixture.py`,
`postgres_semantic_fixture.py` and `postgres_migration_fixture.py` still generate
Mnesia source fixtures. They are not yet a Mnesia-free final release matrix.
Convert their target-side scenarios to `legacy_fixture.materialize` and its sealed
variants; retain source restore/export tests explicitly with the old runtime.
Use the independently retained native projection oracle and migration source
manifest rather than replacing comparisons with the importer's own output.

Current normal releases still include Mnesia and the existing runtime modules.
This checkpoint proves the offline tool boundary and preserves the test inputs;
it does not claim completion of PG-8 or the deferred PG-6 workload qualification.
