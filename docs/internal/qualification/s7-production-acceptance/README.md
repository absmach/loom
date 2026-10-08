# Production acceptance controls — local qualification

Qualified on 7 October 2026 (Europe/Paris) across Loom and Atomic. The
[runbook](../../../archive/design/atomic-production-acceptance.md) describes the evidence
contract, trusted operator boundary, bounded activation, monitoring and rollback.

This checkpoint implements the acceptance and rollout controls. It does not
record a live production activation or authorize legacy retirement.

This is a historical candidate record. The subsequent
[compatibility closure](../s7-compatibility/README.md) removes synchronous restore
and the preview reconnect lease; its evidence binds the updated source candidate.

| Check | Result |
| --- | --- |
| Python corpus, parity and acceptance contracts | 24 passed |
| Atomic focused contracts | Passed, including acceptance and immutable budget receipts |
| Atomic full `mix precommit` | 1742 passed; 1 skipped and 1 excluded |
| Architectural boundaries | Passed |
| Fresh database drop/create/migrate | Passed |
| Accounting recovery | Passed across four VMs and a Loom outage/restart |
| Restore recovery | Passed across two VMs |
| Cohort rollback recovery | Passed across three VMs |
| Acceptance recovery | Passed across four VMs, including competing admissions |
| Release image | Built locally; nonroot writable state, fresh migrations and release APIs passed |
| Owned database/container cleanup | Passed for both runners |

The acceptance drill commits one of two permitted admissions, exits the VM,
and races two independent database connections for the remaining admission.
Exactly one gets Loom ownership. Later VMs revoke the acceptance, disable new
routing, replay the report with different formatting, and verify the same two
budget receipts and original job/binding/command identities. The retained
[monitor observation](synthetic-monitor.json) shows routing closed, acceptance
revoked, two consumed admissions and three still-queued jobs (two Loom, one
Atomic). Outstanding obligations remain visible after rollback.

The [acceptance report](acceptance-report.json) reports
`readiness_qualified: true`, `activation_ready: false`,
`production_cutover: false`, and `legacy_retirement_ready: false`.
`--require-activation-ready` exits with status 1 against this evidence. The
synthetic control-plane attestations used by the tests cannot substitute for the
reviewed corpus, target-runtime cleanup and actual provider accounting inputs.

## Retained evidence

- [Integration report](integration-report.json): exact Atomic and Loom source
  digests, pinned dependency revisions, every integration step and cleanup.
- [Release report](release-report.json): the same Atomic source digest and pins,
  immutable local image identity and release probes.
- [Local checks](local-checks.json): suite results and hashes of the complete
  test, migration and boundary logs retained in the raw run directory.
- Acceptance VM transcripts: [seed](acceptance-seed.log),
  [concurrent admissions](acceptance-race.log), [revocation](acceptance-revoke.log),
  [second restart](acceptance-verify.log).
- Release probes: [operator controls](release-controls.log),
  [nonroot writable state](nonroot-writable-state.log).

Raw runs are `/tmp/loom-acceptance-qualified2-oct7` and
`/tmp/loom-acceptance-release-oct7`. The reports bind the tested working-tree
source hashes; their base Git revisions identify the preceding cancellation
checkpoint, not an assertion that the new changes were already committed.

An earlier diagnostic contract run hit three existing timing deadlines. The
final candidate passed without increasing their timeouts. The first full
recovery run exposed a cohort JSON-encoding failure in monitoring; that was
fixed, covered by a regression assertion and verified by the complete final run.

## Remaining live and retirement work

No reviewed complete legacy-history corpus, target provider environment, live
usage/cleanup receipts or cohort account list was supplied for this checkpoint.
The checker can validate their retained package when available; authenticity and
deployed identity still require the trusted operator's attestation.

The legacy caller audit retains three lease entry points: job execution,
synchronous restore compatibility and preview-cache reconnect. The production
UI uses durable restore requests, but reconnect still needs a coordinated
preview-session/cache migration before legacy leases can be removed. The
compatibility audit and production drain remain independent retirement gates.
