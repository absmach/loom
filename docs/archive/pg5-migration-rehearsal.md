# PG-5 final verification, activation and rehearsal

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../README.md) and
> [current status and roadmap](../internal/roadmap.md). Original evidence and limits remain below.

Status: **PG-5 complete for the revised scope, 2026-09-24.** The full disposable
dashboard migration fixture is qualified. The user confirmed that existing Mnesia
data is disposable test data and does not need to transfer; the preview-clone
migration requirement is therefore waived. The PostgreSQL rollout will use a fresh
database. Runtime default changes, deployment startup and Mnesia removal remain
subsequent transition work.

## Closure decision

The accepted implementation includes pinned export, resumable staging and native
projection, semantic and host-authority checks, source/target public-view comparison,
atomic activation, and pre-execution abort/restore. The qualification below passed
on source committed as `91f13f8`. Existing bounds and unsupported-host restrictions
continue to apply to anyone choosing to use the optional legacy migration tools.

The failed retained-preview attempt remains historical evidence. Its missing
workflow references and signing authority are outside the revised acceptance scope;
no data repair, receipt rewriting, key reconstruction, or further preview import is
required to close PG-5. This closeout changes the plan and evidence record only.
It does not claim the running preview has already switched databases.

This extends the [engine preflight](pg5-engine-preflight.md) with a reviewed
`dashboard-v1` host adapter, immutable source/target public projections, a final
verification transaction, atomic activation, and an abort procedure. It never
starts an owner, worker, schedule dispatcher or host callback during import.

## Supported migration profile

The pinned schema-9 dashboard host transfers drafts, immutable submission
acknowledgements, the complete `dashboard-host-effects` receipt/fence namespace,
its capacity/count, and retained fixture settings. The original signing key is
retained in the protected host settings table. Dashboard SQL startup reloads that
key before starting the engine; missing imported authority fails startup.

The adapter checks every declared host table. Unknown tables, operations, missing
approval provenance, mismatched policy/authority, outstanding external-state
obligations, and nonempty unhandled receiver/outbox namespaces block activation.
It does not invent receiver identities or interpret another host's business data.
Custom deployments require a reviewed adapter and qualification for their host
schemas, receiver identities, outbox claims and external artifacts. The adapter
boundary is `loom_pg_host`; archive content never selects executable modules.

The dashboard's downloadable artifacts are deterministic materializations of
retained attempt output. Their bytes/metadata are compared through the same JSON
encoding rules as the host and checked again after actual host startup. A host
with external artifact storage or expiry overrides must inventory and verify those
obligations separately; the dashboard adapter rejects declared external state.

Final verification is bounded to 10,000 archive rows and 64 MiB of encoded archive
bytes, with the existing 120-second transaction deadline. Larger exports remain
valid for bounded staging/projection but cannot activate under this qualification
profile. The bounded host phase commits its entire mapping and chunk receipts
atomically; interruption replays the same phase without overwriting conflicts.

## Authority input

The operator supplies an **independently trusted** SHA-256 for a protected JSON
file with this shape:

```json
{
  "format": "dashboard-pg5-authority-v1",
  "manifest_sha256": "<trusted export manifest SHA-256>",
  "policy_sha256": "<reviewed policy source SHA-256>",
  "receipt_key_file": "/protected/original-receipt.key",
  "receipt_key_sha256": "<SHA-256 of the original 32-byte key>",
  "expires_at_unix_ms": 0,
  "contexts": [{
    "schema_version": 1,
    "scope": {"application": "dashboard-demo", "tenant": "demo", "resource": "workspace"},
    "actor": {"id": "demo-operator", "authority_ref": "fixture-grant"}
  }],
  "external_state": [],
  "source_writers_stopped": true,
  "target_admission_closed": true
}
```

Replace the expiry with a future millisecond timestamp. Contexts must come from
current host administration, not from an unreviewed archive. The two quiescence
fields are operator assertions: the tool cannot stop external workers or prove
that old credentials have been retired. Freeze the source and all host writers,
verify remote-worker/fence state, and keep target admission closed first.

The policy hash covers the concatenated bytes of `policy.ex`, `operation.ex`,
`remote_operation.ex`, `repair_operation.ex`, and `artifacts.ex`, in that order,
under `examples/dashboard_host/lib/dashboard_host`. Policy changes require a new
reviewed authority snapshot. Hashing the current files does not itself establish
current permission. The selected context list and key identity are the explicit
host authority inputs; this offline adapter does not contact a live identity
provider. Source approval commands are reconstructed from retained audit events,
checked against canonical command receipts, and verified with the original HMAC
key. Repair signatures, effect/result correlations, retry certificates and
continuation policy bindings are also checked. Missing original evidence fails.

The fixture-only `migration_authority.escript` generates this input from a backup
whose writers and key it created itself. It is not a production authority exporter.
Keep the backup, bundle, authority file and key outside routine logs; the importer
emits aggregate counts, digests and sanitized error codes only.

## Procedure

Use the migration-role connection settings from the
[operator guide](../../tools/postgres_import/README.md). On a fresh target, first
complete `install`, `stage`, `install-projection`, `project` and `verify`.
Then install the completion extension explicitly:

```sh
python3 scripts/import_postgres_bundle.py install-completion
```

Run each subsequent command with the same trusted source and authority bindings:

```sh
python3 scripts/import_postgres_bundle.py host /protected/bundle \
  --migration-id deployment-1 --expected-sha256 <manifest-sha256> \
  --authority /protected/authority.json --authority-sha256 <authority-sha256>

python3 scripts/import_postgres_bundle.py verify-final /protected/bundle \
  --migration-id deployment-1 --expected-sha256 <manifest-sha256> \
  --authority /protected/authority.json --authority-sha256 <authority-sha256>
```

`verify-final` uses one read-only repeatable-read snapshot for all engine rows,
host state, signatures, controls, retained reports/audits, schedules, counter
floors and public projections. The immutable native snapshot store exposes no
write or allocation API. Only the live elapsed duration of nonterminal workflows
is excluded from equality; durable timestamps and terminal durations compare.
Passing this diagnostic does not persist approval or enable ownership.

Explicit `activate` takes the same arguments. It first locks all existing core,
staging and host tables against writers, rechecks the entire frozen target and
unexpired authority, then commits all instance activation flags and one immutable
migration receipt together. Schedules and delayed retries must be quiescent;
import never changes their deadlines, bounds, claim state or original receipts.
The runtime role cannot update activation flags, delete instance registrations,
or change import receipts/chunks; its instance updates are limited to ownership
fences. Completion installation also tightens targets provisioned with older
runtime grants. Runtime ownership and ordinary fresh-instance creation remain
available. Direct SQL permission checks cover this boundary.
No owner starts as part of activation. Reopen the host deliberately using normal
conservative recovery, which suspends interrupted work and preserves terminal work.

Concurrent activation is serialized. A lost COMMIT acknowledgement returns
`commit_unknown`; do not infer rollback. Inspect the durable result without
requiring the old authority file/key to remain available:

```sh
python3 scripts/import_postgres_bundle.py completion-status \
  --migration-id deployment-1 --expected-sha256 <manifest-sha256>
```

Before any target owner starts, `abort` with the same bundle/authority arguments
can return every instance to `importing`, remove the activation receipt and revoke
host runtime grants. It re-verifies preserved data and refuses changed targets.
It does not delete the target or start the source. Reopen only the untouched source
backup after checking external-worker/fence state. Once an owner epoch advances,
abort is refused even if no execution is known to have occurred. There is no
reverse migration after PostgreSQL accepts work; recover forward or reconcile
explicitly.

Retain the frozen source/export, authority identity and migration receipt under
the deployment's backup retention policy. Live cutover belongs to PG-7.

## Qualification

```sh
python3 scripts/check_postgres_migration.py --output /tmp/loom-pg5-migration-check
```

The gate uses disposable databases and a full two-instance dashboard backup. It
covers host phase replay, read-only final verification, revoked/expired/wrong
policy and key inputs, corruption after successful preflight, killed activation,
lost confirmed COMMIT, concurrent activation, pre-execution abort, source restore,
two fresh SQL host VMs, receipt replay, artifacts/reports, scope isolation, paused
schedules, and refusal to abort after ownership. Independently re-exported forged
approval signatures and enabled schedules retain valid archive checksums and
project successfully but must fail activation.

`/tmp/loom-pg5-migration-15/report.json` passed all **23 scenarios**, migrating
**273 archive rows across two instances** and comparing **30 public views**.
The run killed one activation VM, withheld one confirmed activation COMMIT reply,
restored the source after abort, and restarted the actual SQL host twice. Direct
runtime SQL mutation of activation metadata was denied. Foundation, source hash
stability and fixture/container cleanup passed. The final source SHA-256 is
`da3ab7230d9f69c3de02565227eb536289b04ab5eac3d1fa29cd4de69386d916`.

The native suite passed **267 tests**. The PostgreSQL store regression passed
**8 tests**, including normal ownership under the restricted grants, in
`/tmp/loom-pg5-completion-store-1/report.json` on the same source. Architecture,
Erlang warnings-as-errors compilation, Python syntax and whitespace checks passed.
Staging/projection regression passed all **24 scenarios** on the same source in
`/tmp/loom-pg5-completion-projection-3/report.json`, including two killed writers
and two lost confirmed COMMIT replies.
Semantic regression passed all **19 scenarios** (fourteen checksum-valid
corruptions) in `/tmp/loom-pg5-completion-semantics-3/report.json` on the same
unchanged source. All four gate reports include successful cleanup.
No live deployment or paid-provider calls ran. The combined release suite was not
rerun; these records do not close PG-6.

The user waived deployment-specific legacy transfer because the retained data is
only test data. PG-5 closes on the qualified full fixture under that revised scope.
PG-6 still requires full release, restore and performance qualification. Any future
legacy-data transfer must separately qualify its actual inventory and authority.


## Retained preview checkpoint: blocked

Historical diagnostic, superseded as a project blocker by the closure decision
above. The failed import result remains unchanged.

The current-preview manifest at `/tmp/loom-dashboard-current-preview.json` identifies
`http://localhost:4115/loom` and `/tmp/loom-dashboard-preview-vxtyanje`. The retained
`mnesia/loom-before-schema-9-1790038761214767012.backup` was inspected read-only;
the running preview was not stopped, opened for writes, or changed. This is a
historical checkpoint, not a fresh snapshot of the running preview.

The original backup SHA-256 is
`946e764873f7deaf8e28025ef38bef3f521648114dfbc0d21471c63ceef415c4`.
An isolated fallback restore verified all **654 rows** exactly, then upgraded the
single instance from schema 8 to 9 through the normal store upgrade. Every
non-schema row remained unchanged; no engine or host was started. Export produced
six chunks with manifest SHA-256
`ae21af74f410b058648e6b1be9fb16fe591e1f6f8b683e95c8f717a5d6224248`.
Both schedules were paused with no pending occurrence.

The sealed bundle passed verification and inactive PostgreSQL staging. Projection
passed all chunks through schedule commands, then rejected the first schedule-
occurrence chunk. Independent backup inventory found **55 schedule occurrences
referencing 55 absent workflows**, alongside 23 retained workflows. This matches
the documented 2026-09-21 preview cleanup, which removed recurring demo workflows
while retaining occurrence receipts. The SQL workflow foreign key prevents importing
this history unchanged. Native projection reported `postgres_error`; the Python
wrapper currently renders that class as `staging_failed`.

The checkpoint also contains **four approval events** and **no persisted fixture
signing key**. The preview launcher supplies no authority-file/key reference, and
the legacy dashboard generates an ephemeral signing key at application startup.
Independent current authority and the original signing authority have not been
supplied. Their absence blocks final signature verification independently of the
missing workflow references.

Evidence and protected clone/export artifacts are under
`/tmp/loom-pg5-preview-readiness`: `backup-inventory.json`,
`reference-inventory.json`, `sql-report.json`, and per-phase logs. Both disposable
PostgreSQL attempts were cleaned up. Final engine verification, host migration,
activation and rollback rehearsal were not reached. No source record, receipt or
signature was repaired or rewritten, and this failed checkpoint is not PG-5 exit
evidence.

For a future optional import of this checkpoint: select a complete checkpoint, or
review a reconciliation that accounts
for the missing historical workflows and preserves the required receipt/history
guarantees; supply its independently trusted current authority and original signing
key references; then repeat the full isolated completion/rollback rehearsal.
