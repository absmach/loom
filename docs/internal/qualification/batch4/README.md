# Batch 4 local acceptance baseline — 8 October 2026

This checkpoint refreshes the Atomic integration against Loom `cf7b959` after
the authoring, timezone and HA batches. Atomic remains the unchanged `65d18fbe`
candidate. Tests run from a disposable Atomic copy and against runner-owned
PostgreSQL databases; the original Atomic checkout and deployed services are
untouched.

| Check | Result |
| --- | --- |
| Python corpus/parity/acceptance contracts | 24 passed |
| Focused Atomic/controller integration | 178 passed; 1 skipped |
| Full Atomic `mix precommit` | 1,769 passed; 1 skipped and 1 excluded |
| Architecture and fresh migrations | Passed |
| Accounting outage/restart and fresh-VM settlement | Passed |
| Restore receipt recovery | Passed |
| Cohort rollback and ownership retention | Passed |
| Acceptance budget race, revocation and restart | Passed |
| Synthetic boundary replay | All 9 cases matched |
| Integration-owned database/process cleanup | Passed |
| Replay-owned database/process cleanup | Passed |

[Integration report](integration-report.json) binds the actual Atomic and Loom
source digests, pinned dependencies, qualification runner and completed steps.
[Local checks](local-checks.json) retain test summaries and raw log digests.
[Parity report](parity-report.json) binds the nine synthetic comparisons to the
same candidate. It does not satisfy the real-history gate. The strict
`--require-activation-ready` check correctly exits 1 against this local evidence.

## Release evidence carried forward

[Candidate checks](candidate-checks.json) compare the original Atomic source,
dependency pins, Dockerfile and lockfile against the retained
[release report](../s7-compatibility/rollout-candidate/release-report.json).
All four comparisons pass, and Docker inspection confirmed the same local image:
`sha256:0b4e0bc9fdcfd2e52e2ee24af0dcdbfea7dd3d5870090563552ba45e6bcc72fa`.
The image is not rebuilt in this run. This is not a claim about the identity of
any live deployment. Changed candidate or packaging inputs require fresh evidence.

## Retained failed attempt

[Initial integration](initial-integration-report.json) passed migrations and the
178 focused contracts, then failed three `SmokeTestScriptTest` browser cases in
full precommit. The isolated clone omitted the original installed browser
dependencies; Node's non-JSON error output reached the tests' JSON decoder.
The installed dependencies and tracked smoke-test lockfile were restored in the
disposable copy. The entire integration command then passed on unchanged product
source, without weakening assertions or timeouts. Both runs cleaned up their
owned resources. The initial full-suite log hash is in `local-checks.json`.

## Acceptance and next work

[Acceptance report](acceptance-report.json) records:

- `readiness_qualified: true`, with no local qualification issues.
- `activation_ready: false` and `production_cutover: false`.
- `legacy_retirement_ready: false`.

No reviewed real-history corpus, target runtime, cohort accounts or live provider
evidence package was supplied. There were no paid provider calls, production
activation or legacy deletions. See the
[batch 4 record](../../../archive/design/providers-atomic-batch4.md) for the concrete live
inputs and remaining rollout/retirement sequence.

Raw run directory: `/tmp/loom-batch4-43fid1ql`. Integration uses
`integration-browser-ready`; the original failed attempt remains in `integration`.
These temporary files include fixture data and local configuration and are not
automatically published. Only reviewed reports and log hashes are retained here.
