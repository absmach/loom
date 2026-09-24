# Frozen synthetic legacy corpus

`fixtures.zip` is a **test-only** corpus generated from an isolated checkout of
legacy-capable runtime revision `75e30560f143f8fb9947a4a4ea5e4ba64604200f`, using
Erlang/OTP 29. The export format/layout remains pinned to
`adaa9f7c77dd732fc5bd2808b8b987811c61882c`. These pins serve different purposes:
the former reproduces the complete fixture generator, the latter identifies the
supported schema-9 source layout. Neither is the live PostgreSQL preview.

All data, contexts, reports, receipts and signing keys are synthetic. **The keys
are public test material, never deployment credentials.** No file was copied from
the selected preview or its preserved Mnesia directory.

The checked-in `catalog.json` is the trust anchor. It records the archive hash,
each file's hash/size, each export's separately retained manifest seal, original
backup digests, source revisions and exporter/generator hashes. The sealed corpus
contains 23 variants in 115 files (approximately 823 KiB compressed):

- Base two-instance dashboard restore fixture.
- Rich projection fixture, plus orphan, unknown-atom and oversize variants.
- Enriched semantic fixture and all 14 existing semantic corruption variants.
- Full migration fixture and invalid-signature/unpaused-schedule variants.
- Migration source `manifest.term` for later target-side comparison; an independent
  projection oracle decoded from the original backup as `source-rows.term`.
- Migration authority templates and public test signing keys. Templates expire at
  zero and use relative key paths. A test must explicitly issue a fresh short-lived
  authority declaration in its isolated copy; the template alone authorizes nothing.

`source-rows.term` and `manifest.term` are trusted native fixture terms, not input
formats for uploads. The archive bundles themselves retain the bounded tagged JSON
format and production verification rules. Negative variants are checksum-valid
archives; later projection/semantic/authority checks must reject their content.

## Consume without Mnesia

`scripts/legacy_fixture.py` uses Python only. `materialize(new_directory)` checks
the archive against the catalog, rejects an unexpected file inventory, verifies
file hashes, creates private files, and runs the bundle verifier for every variant.
It never starts a source runtime or reads a Mnesia backup.

`authority(directory, "migration")` creates a new test declaration with at most
one hour of validity, using the immutable synthetic key and policy identity. It
never renews or changes stored workflow receipts. A changed host policy still
requires review; the consumer does not silently replace its fingerprint.

```sh
python3 scripts/check_frozen_legacy_import.py --output /tmp/loom-pg8-frozen-check
```

This check creates an isolated OTP installation view without the Mnesia library,
asserts that both its module and application are unavailable, and imports the frozen
migration bundle into an owned disposable PostgreSQL database. It covers stage,
projection, semantic verification, host conversion, final public-view/signature
verification, activation/replay and pre-execution abort. The normal Loom release
still contains Mnesia until the later PG-8 removal steps; this check establishes
the offline tooling boundary only.

## Regenerate explicitly with the old runtime

```sh
python3 tools/legacy_mnesia_export/generate_fixtures.py \
  --output /tmp/new-reviewed-legacy-fixtures
```

Requires the pinned revision in local Git history, OTP 29, Elixir, rebar3 and the
existing dependency caches (`examples/dashboard_host/deps` and the native
`epgsql`/`pooler` build directories). It archives the exact old revision into a
private temporary checkout, builds its Loom code there, and runs its source,
mutation and exporter scripts. The current runtime is never used as a Mnesia
source. There is no dependency fetch, live deployment access or automatic fixture
refresh. The output directory must be new.

Generated source timestamps and random synthetic authority make a new generation
a new artifact; do not expect a newly generated backup to have the existing seal.
Review and qualify both `catalog.json` and `fixtures.zip` together before replacing
this version. Ordinary importer tests must consume the checked-in corpus, not run
the generator. Historical PG-5 harnesses are converted to this corpus in PG-8 step 2.
