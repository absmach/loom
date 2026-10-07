# S7 rollout candidate — 7 October 2026

Candidate: Atomic `65d18fbe`, on `codex/s7-parity-startup-screenshot`, with
[draft PR #229](https://github.com/absmach/atomic/pull/229). It contains Atomic
`86497ac6` and the test-only parity correction below. Remote main advanced during
qualification; these results apply to this fixed candidate, not later main.
The parent [compatibility closure](../README.md) remains a historical record.

| Check | Result |
| --- | --- |
| Focused Atomic contracts | 178 passed; 1 skipped |
| Full `mix precommit` | 1,769 passed; 1 skipped and 1 excluded |
| Architectural boundaries and fresh migrations | Passed |
| Accounting, restore, cohort and acceptance restart drills | Passed |
| Existing synthetic parity corpus | All 9 cases matched |
| Local release image, writable state, migrations and release APIs | Passed |
| Owned database/container cleanup | Passed |

The first parity run caught an unhandled optional startup screenshot: its scratch
marker and Vite build were rejected as unrecorded verifier commands. Product
outcomes matched. The test-only runner now acknowledges only the exact session
marker and returns screenshot-unavailable for that session's optional build.
Regression coverage checks both provenance kinds, preserves the recorded verifier
failure, and rejects another session's scratch paths. No production behavior or
acceptance rule was changed.

[Integration](integration-report.json), [parity](parity-report.json) and
[release](release-report.json) bind the same Atomic source and dependency pins.
Their base revision is the pre-commit parent; the source digest binds the tested
working tree subsequently committed as `65d18fbe`. The Airlock pin is
`1fe2f4313aa145fc5e706ccc05d84cdcd3ff9ea6`. The release report retains the exact
local image identity. [Local checks](local-checks.json) retain raw log hashes,
including the initial failed parity comparison.

Raw runs: `/tmp/atomic-s7-candidate-oct7`,
`/tmp/atomic-s7-current-parity-fixed-oct7` and
`/tmp/atomic-s7-candidate-release-oct7`.

## Live work remains blocked on inputs

The [acceptance result](acceptance-report.json) reports local readiness qualified,
activation unavailable, no production cutover and no legacy retirement.
Available corpora are synthetic. Neither repository has GitHub deployment
records, and no live target, account cohort or reviewed external evidence package
was supplied in this session. The operator input request remains unanswered.

To proceed, identify the deployed Atomic/Loom environment and cohort account
UUIDs, and provide the reviewed real-history corpus and provider evidence if
already collected. Otherwise collection must occur in that selected environment.
The existing S7 sequence remains real acceptance, bounded rollout, observed drain,
then deletion of the replaced legacy orchestration. This candidate adds no new
workstream and does not authorize retirement before that drain.
