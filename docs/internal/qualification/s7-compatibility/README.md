# Atomic restore compatibility closure

The subsequent [fixed rollout candidate](rollout-candidate/README.md) requalifies
newer Atomic changes and its updated Airlock pin. This page retains the original
compatibility-closure evidence.

Qualified on 7 October 2026; Atomic candidate committed as `8e123f50`.
The two remaining compatibility paths are closed:
the unused synchronous `Versions.restore/3` API is removed, and restored preview
reconnect no longer acquires a legacy lease or overwrites generation files.
It rebuilds immutable version source through the existing bounded cache, boots
a separate mutable workspace with the pinned build, and serializes retirement
and explicit restart against session lending.

| Check | Result |
| --- | --- |
| Atomic focused contracts | 177 passed; 1 skipped |
| Atomic full `mix precommit` | 1,745 passed; 1 skipped and 1 excluded |
| Architectural boundaries and fresh migrations | Passed |
| Accounting, restore, cohort and acceptance restart drills | Passed |
| Existing synthetic parity corpus | All 9 cases matched |
| Python evidence-tool contracts | 24 passed |
| Local release image, writable state, migrations and release APIs | Passed |
| Owned database/container cleanup | Passed |

Regression tests cover source-cache eviction and reconstruction, corrupt bundle
rejection, expired but unrevoked grants, a preview boot overtaken by new work,
mutable session isolation, borrowed-session protection and explicit restart.
The [fresh-VM transcript](restore-verify.log) also proves cold restored-preview
source reconstruction without a generation workspace or a legacy lease.

The [integration report](integration-report.json), [parity report](parity-report.json)
and [release report](release-report.json) bind the same Atomic source digest and
pinned dependencies. Base Git revisions identify the preceding committed
checkpoint; source digests bind the tested working tree. After integration, only
the acceptance checker's blocker wording changed to remove the deleted API.
Its Python contracts passed afterward; parity records the updated Loom tooling
digest. [Local checks](local-checks.json) retain the test counts and raw log hashes.

Raw runs are `/tmp/atomic-compat-final-oct7`, `/tmp/atomic-compat-parity-oct7` and
`/tmp/atomic-compat-release-oct7`. Earlier diagnostic runs caught a missing default
cache root and incorrect new fixture expectations; those were fixed before the
final qualification. No test timeouts were increased.

The [acceptance report](acceptance-report.json) confirms local readiness and keeps
live activation and legacy retirement closed. The fixtures remain synthetic;
there was no production activation or paid provider call.

The remaining S7 work is finite: reviewed real-history and provider evidence,
the selected bounded live cohort, observed drain, then deletion of the replaced
legacy dispatcher, reconciler and lease execution paths. `Orchestration.Execution`
is the only remaining production lease-acquisition entry point. The
[caller audit](../../../archive/design/s7c-readiness.md#caller-audit-and-deletion-boundary) and
[fixed finish line](../../../archive/design/loom-completion-plan.md#atomic-release-finish-line--2026-10-07)
record that boundary. No additional compatibility framework is pending.
