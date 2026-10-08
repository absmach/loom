# PG-5 read-only engine preflight

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../README.md) and
> [current status and roadmap](../internal/roadmap.md). Original evidence and limits remain below.

Status: implemented and qualified for the read-only engine preflight boundary.

This fourth PG-5 checkpoint adds a read-only verification command after
[native projection](pg5-native-projection.md). It checks the projected copy against
the archive and checks the engine's retained identity and protocol relationships.
It never opens an instance, invokes host policy, dispatches an operation, allocates
an ID, changes a receipt, or activates the target.

```sh
python3 scripts/import_postgres_bundle.py verify /protected/bundle \
  --migration-id deployment-migration-1 --expected-sha256 <trusted-manifest-sha256>
```

Use the migration-role connection settings in the [operator guide](../../tools/postgres_import/README.md).
The command re-verifies the entire local bundle, then checks each staged source
chunk in a fresh `REPEATABLE READ READ ONLY` SQL transaction. Each transaction
checks the core/staging/projection schema, trusted manifest, complete projection,
source chunk digest, phase receipts and unchanged inactive instance registrations.
Native payloads, indexed fields, collection children and counters must still match
the source. No schema extension or verification table is installed.

## Checks

- Workflow submission/context contracts, canonical submission digests, deterministic
  instance/scope/workflow identities, task IDs, definitions and dependency graphs.
- Workflow/task/attempt status vocabularies, retained revision bounds, parent
  relationships and identifiable task-history entries.
- Operation identities, attempt generations, deadlines/output limits, canonical
  input digests and correlated result envelopes. Retained retry certificates and
  predecessor links must agree with their original attempts and workflow receipts.
  Superseded attempts without the required retry evidence are rejected.
- Workflow command receipt bindings. Receipts which retain only a digest and reply
  cannot have their original command digest independently recomputed; those bytes
  remain preserved rather than being presented as authenticated evidence.
- Activity sequence bounds, retained attempt-report revisions, reconstructed report
  command digests and effective reported values. These remain host-supplied evidence.
- Known controls, retained control-command digests, bulk identities and digests,
  schedule/template/occurrence relationships and retained schedule-command digests.
  Every imported instance must retain its local-worker, operation-budget and
  outstanding-operation controls; absent roots cannot become runtime defaults.
- Counter values/floors and original legacy import receipt identity/digest/floor
  bindings. Original standalone snapshots are not reconstructed from a receipt.

Unknown shapes or unsupported values fail closed with sanitized error codes.
Referenced native collections are paged with fixed row and byte limits, and the
existing connection/statement/transaction deadlines apply. A timeout or rejection
never writes a repair, renews a deadline, resets an attempt bound or drops source
values. Logs contain aggregate counts and error codes, not source payloads or keys.

## What a passing result means

`engine_preflight: passed` is a diagnostic result for a quiescent import target.
It is **not a durable verification receipt or an activation token**. Each source
chunk has its own consistent read snapshot; the command does not claim one global
snapshot across chunks or protect against concurrent administrative changes.
A later activation gate must verify the final frozen target under its own atomic
boundary. Re-run preflight after any target change.

`state: importing` and `activation_ready: false` remain unchanged. Host authority
and public-view comparison explicitly remain `pending`. Loom's protocol validates
receipt correlation; receipt authenticity and current effect authority belong to
host policy. This tool does not read signing secrets or call host policy to invent
that assurance. Declared host tables, effect/outbox namespaces, receiver identities,
external artifacts and signing material still need checked host migration and
verification. Audits, repair/continuation policy and all original provenance still
need the final host-aware/public-view verification gate.

The [completion gate](pg5-migration-rehearsal.md) implements host-aware validation,
read-only source/target public-view comparison, atomic activation and migration/
rollback rehearsal for the reviewed dashboard profile. The engine-only `verify`
command retains its diagnostic boundary; use the separate final gate for activation.
No live deployment is accessed by this checkpoint.

## Qualification

```sh
python3 scripts/check_postgres_semantics.py --output /tmp/loom-pg5-semantics-check
```

The runner uses a disposable dashboard backup and new PostgreSQL databases. It
checks a positive source, concurrent verification, byte-for-byte table fingerprints,
blocked ownership, and independently re-exported sources with valid archive
checksums but altered identities, digests, graph edges, statuses or receipt/result
bindings. Such sources can be projected successfully and must still fail preflight.

`/tmp/loom-pg5-semantics-4/report.json` passed on source SHA-256
`f8f03aeb81a2b2db6dbdd2c1fd262d9b3f9da1dc9f26311eab33ea97d460df7f`.
All **19 scenarios** passed with **154 core records across two instances**, one
original import receipt and four declared host migration obligations. Fourteen
independently re-exported semantic corruptions were rejected after successful
projection, including missing required controls and superseded attempts without
retry evidence. Concurrent fresh-VM verification preserved every native/staging
table fingerprint. Execution ownership stayed blocked and activation stayed false.
Source hashes, fixture cleanup and container cleanup passed.

The projection regression passed separately in
`/tmp/loom-pg5-semantics-projection-regression-2/report.json`: all 24 staging and
projection scenarios, 201 archive rows across two instances, two killed writers
and two withheld confirmed COMMIT replies. Its source SHA-256 is
`f8f03aeb81a2b2db6dbdd2c1fd262d9b3f9da1dc9f26311eab33ea97d460df7f`.

Both qualifications passed against the same unchanged source. Foundation checks,
native build, Erlang warnings-as-errors compilation, Python syntax, architecture
and whitespace checks passed. Core SQL schema remains 8; shipped application code
is unchanged. The full combined release suite was not rerun. No live deployment
or paid provider calls were used.
