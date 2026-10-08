# Batch 4 — provider acceptance and Atomic migration

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

Status: **local baseline refreshed; live integration deferred for v0.1.0**
(8 October 2026).
This was the fourth agreed release batch. The owner subsequently selected a
standalone Loom platform tag and a future Jarvis application in a separate
repository; see the [current release scope](loom-completion-plan.md#v010-platform-release-scope--2026-10-08).
The existing acceptance, cohort,
rollback and drain controls remain the implementation baseline; no additional
control framework is planned.

## Candidate and local qualification

Loom starts at `cf7b959367850a1b32c97dc479011e25f0360cdb`, after authoring,
timezone scheduling and bounded coordinator HA qualification. The available
Atomic checkout remains at `65d18fbe`, the retained
[rollout candidate](../../internal/qualification/s7-compatibility/rollout-candidate/README.md).
Its qualified source digest, three dependency pins, Dockerfile and lockfile still
match that candidate. The exact previously tested image remains locally available:
`sha256:0b4e0bc9fdcfd2e52e2ee24af0dcdbfea7dd3d5870090563552ba45e6bcc72fa`.
This is local image identity, not evidence of a deployed production image.

The 24 Python corpus, parity and acceptance contract tests pass. Current-Loom
integration qualification passes using an isolated copy of Atomic and runner-owned
disposable databases: 178 focused tests, the full 1,769-test precommit, architecture
checks, fresh migrations and accounting/restore/cohort/acceptance recovery drills.
All nine synthetic replay cases match; both runners cleaned up their resources.
The original Atomic checkout is not edited. Its existing untracked `priv/` content
is left untouched. See the [batch 4 evidence](../../internal/qualification/batch4/README.md).

The Atomic image evidence is carried forward after comparing its qualified source,
pins, Dockerfile and lockfile and confirming the exact image locally. It was not
rebuilt or deployed in this run. Loom's newer service is checked by the refreshed
integration and replay runs. Synthetic replay remains synthetic regardless of
which product code executes it.

The first full run failed three browser smoke tests because the isolated test
copy lacked the original installed browser dependencies. Restoring that local
setup and the tracked lockfile allowed the unchanged candidate to pass. The
failed run and its log digest remain in the evidence; no assertion, timeout or
product code was changed to make it pass.

## Inputs for live qualification

The current session has not selected a deployment, provider runtime or account
cohort, and has not supplied a reviewed real-history corpus or live provider
evidence package. The next operator input is:

- Atomic/Loom deployment identifiers and the intended runtime/provider, including
  immutable application/runtime images and the applicable cluster/namespace.
- Reviewed account UUIDs, service profile and bounded lifetime admission count.
- Location of the reviewed sanitized real-history capture/corpus, or the selected
  environment from which to capture it.
- Location of existing provider cleanup/usage receipts, or the concrete collection
  run to execute in that environment with its allowed spending and resource limits.

Use the existing [capture/replay contract](atomic-parity.md) and
[production acceptance runbook](atomic-production-acceptance.md). Do not relabel
synthetic inputs as recorded histories. Reviews bind source, images, deployment,
accounts and actual observations; package validity alone does not activate routing.

The retained Kubernetes probe covers paused writer termination, receipt recovery
in a fresh VM, refused identity reuse and an unobserved session remaining unknown.
Interrupted provisioning and lost-stop-reply observations must also be collected.
A different runtime needs authoritative receipts from that actual provider;
passing the Kubernetes probe does not qualify it.

## Remaining execution sequence

1. Replay the reviewed complete histories against the chosen unchanged candidate.
   Resolve actual parity failures and retain unsuccessful attempts.
2. Collect all six cleanup scenarios and actual usage/cost receipts, including
   late receipts, duplicate settlement replay, fresh-VM recovery and durable
   no-start zero settlement. Confirm held reservations reach zero and pricing
   catches up.
3. Assemble and review the existing activation package. Verify the deployed
   identity, then register it and activate only the selected bounded cohort.
4. Observe accepted work and exercise routing rollback. Preserve accepted owners,
   workers, relay, cleanup and billing recovery until their obligations settle.
5. Quiesce admissions, review the production and legacy drain evidence, then
   remove the replaced Atomic dispatcher, reconciler and lease execution paths.

Batch 3 needs deployment-specific qualification if this target requires separate
physical failure domains, a production load balancer or PostgreSQL promotion.
The two-process, single-primary result does not establish those guarantees.

The retained repository boundary in the
[completion plan](loom-completion-plan.md#resume-after-pc-restart--2026-10-08)
requires explicit repository-specific authorization before Atomic/Airlock edits,
deployments or cleanup. This checkpoint performs local Loom qualification and
does not enable a production cohort or retire legacy execution.

## Release closure

The integration remains open until the live and retirement evidence passes.
Under the owner's revised platform-release scope, those gates and batch 1's
independent Codex CLI/Claude Code trials are deferred work with explicit limits,
not prerequisites for the v0.1.0 tag. Documentation, packaging, compatibility and
tagging remain part of platform release closure. See the
[release notes](../../releases/v0.1.0.md); no live gate is marked passed by deferral.
