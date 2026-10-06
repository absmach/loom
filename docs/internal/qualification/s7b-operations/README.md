# S7b operation recovery qualification

This checkpoint extends the recovery implementation. It does **not** close S7b:
complete sanitized legacy histories and a target provider environment were not
available. Real pipeline/browser/publication parity and actual provider cost
evidence remain unrun. Production traffic and legacy deletion remain gated.

[Integration evidence](integration-report.json) passes **82 cross-service tests**
(60 Atomic, 22 controller), fresh migrations, all four accounting VMs, the Loom
outage/restart and container cleanup. [Local checks](local-checks.json) record
Atomic's green full precommit: **1,277 core, 389 web, 100 controller and 6 billing
tests**, with 2 excluded core cases. The core count includes service tests because
this run supplied the separate qualification service. Architecture checks passed.
The Airlock adapter/provider regressions pass **44 tests**, provider ownership
passes **14**, and corpus integrity validation passes **4**. The Airlock checkout
was advanced to Atomic's pinned `518a19c` base before provider regression testing;
the local source digest includes the uncommitted cleanup change.

## Reproduction

From Loom, with the sibling Atomic checkout and dependencies installed:

```sh
python3 scripts/check_atomic_shadow.py --local-client --recovery --precommit \
  --output /tmp/atomic-s7b-operations
python3 -B scripts/qualification/test_atomic_corpus.py
```

The first command owns its disposable PostgreSQL container and fresh databases.
It runs the product contracts, full Atomic precommit and architecture checks,
then four fresh Atomic VMs. The first VM reserves a call and retains unknown
usage plus its protected credit hold. Loom is stopped before the second VM
records reviewed resolution. After Loom restarts, the third VM delivers the
retained receipt, checks that pricing must catch up before credit release, and
settles it. The fourth VM verifies unchanged original evidence, one usage fact,
one settlement and no remaining delivery. Provider measurements and cleanup in
this accounting fixture are explicitly synthetic; no model calls occur.

The service host reserves 1,000 microunits per v2 operation to cover its fixture
model-call bounds. Version-one shadow operations retain their 10-unit budget.
Production reservations must cover the deployment's reviewed cumulative model
bounds. This was previously untested by the process-local gateway fixtures.

## Cleanup changes and supported limits

Loom records interrupted provisioning and failed callbacks as finishing. Recovery
can inspect and stop a prepared session after a lost creation reply without
repeating creation or execution. An absent session stays unknown. Cancellation
between provider creation and runtime binding retains a cancellation completion
and still requires observed cleanup.

The Airlock Kubernetes provider adds `stopped/1` for sessions created with
`cleanup_evidence: true`, requested by the Loom adapter. Configure Atomic's worker
with `evidence: Airlock.Runner.Kubernetes` when deploying these coordinated changes.
Evidence Pods carry `airlock.absmach.io/cleanup-evidence`. They retain their UID
and finalizer after graceful deletion, preventing delayed creation from reusing
the same session name. Cleanup requires a terminal phase and actual termination
records for every declared regular, init and ephemeral container. A 404, deletion
request, node loss, unknown container status or missing termination record never
counts as proof. Network policy remains until termination is observed.

This profile requires Kubernetes 1.27+, trusted Pod status writers and retained
namespace authority. Kubernetes documents the terminal transition before deletion
and the limitations of force deletion in its
[Pod lifecycle documentation](https://kubernetes.io/docs/concepts/workloads/pods/pod-lifecycle/).
Airlock does not remove evidence finalizers. Retire creation authority for the
namespace before archiving/removing these Pod tombstones; ordinary Pod TTL/GC must
not remove them. Pending sessions with no authoritative termination observation
remain unresolved. Retained Pods consume control-plane storage, so deployment
retention and namespace retirement must be planned before rollout.

The live probe creates an explicitly named **new** qualification namespace and
retains its evidence. It pauses a real writer, requests session stop, waits for
terminal evidence, refuses repeat creation, and checks the receipt from a fresh
VM. Set `KUBECONFIG`, `AIRLOCK_QUAL_NAMESPACE` (beginning `loom-s7-`),
`AIRLOCK_QUAL_IMAGE`, and `AIRLOCK_QUAL_RUNTIME_CLASS` for an authorized test cluster:

```sh
cd packages/loom_airlock
mix run ../../scripts/qualification/kubernetes_cleanup.exs stop /tmp/kube-cleanup.json
mix run ../../scripts/qualification/kubernetes_cleanup.exs verify /tmp/kube-cleanup.json
```

This probe is **not run** in this checkpoint. It qualifies cleanup on the selected
runtime only, not model-provider behavior, network partitions, preview lending or
the entire deployment isolation profile. Keep any failed probe's namespace for
inspection; the script never adopts or deletes an existing namespace.

## Complete legacy-history intake

`scripts/check_atomic_corpus.py` verifies an explicitly supplied sanitized corpus:

```sh
python3 scripts/check_atomic_corpus.py /path/to/corpus/manifest.json \
  --output /tmp/corpus-intake.json
```

A manifest has `schema_version: 1` and `cases`. Each case has a unique `id`,
`scenarios`, `provenance` and `artifacts`. Provenance names `kind`
(`recorded_legacy` or `synthetic`), `source_revision`, `capture_ref` and
`sanitization_review_ref`. The references identify already reviewed sanitized
data; the validator does not certify anonymization or provenance authenticity.

Each artifact is `{ "path": "relative/file", "size_bytes": 123,
"sha256": "sha256-of-sanitized-bytes" }`. Required roles are `input`,
`workspace_before`, `workspace_after`, `model_tool_history`, `verification`,
`legacy_observation` and `provider_usage`. Resumption also needs
`conversation_before` and `conversation_after`. Keep CLI auth/config out of
conversation artifacts. Paths cannot escape the corpus or traverse symlinks;
file, manifest, case-count and aggregate byte bounds apply.

Required recorded scenarios are `verified_generation`, `repair_success`,
`repair_exhaustion`, `resumed_conversation`, `preview_cache`,
`publication_success` and `publication_rejected`. Synthetic cases never satisfy
recorded coverage. This tool validates artifact integrity and role coverage; it
does not replay pipelines or treat supplied observations as a new parity result.
The replay driver and content-level adapters must be bound to the supplied
histories before running real parity. Existing CLI streams alone are insufficient.

## Accounting changes

Gateway receipt capture now rejects a reported model different from the admitted
model. When a provider omits model identity, the retained call uses the model
already admitted by policy. Missing cost/token measurements remain unknown.
Incomplete or inconsistent deployment bounds fail admission without raising.
Additional tests use the real billing adapter to retain liability during an
outage and release the hold only after the pricing cursor advances.

Atomic's existing package pins remain unchanged. The local Loom adapter and the
Airlock cleanup change must be published/pinned together before deployment.

Before publication, Airlock was fast-forwarded to upstream `6b67e3e`. All **44**
adapter/provider regression tests passed again on that base;
[`airlock-main.log`](airlock-main.log) and `airlock_main_revalidation` in the local
checks retain this additional candidate separately from the original evidence.
