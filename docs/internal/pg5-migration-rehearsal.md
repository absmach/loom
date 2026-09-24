# PG-5 final verification, activation and rehearsal

Status: implemented and qualified on the full disposable dashboard fixture. The
selected preview clone is still required before the full PG-5 exit gate can close.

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

A selected preview clone must pass the same gates with its actual inventory and
current authority before claiming the complete PG-5 exit gate. This fixture gate
does not substitute for that deployment-specific rehearsal or for PG-6's full
release, restore and performance qualification.
