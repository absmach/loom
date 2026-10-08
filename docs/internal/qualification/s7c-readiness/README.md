# S7c readiness qualification — 2026-10-06

The isolated readiness slice is qualified. **Production cutover and legacy
retirement remain blocked.** [acceptance.json](acceptance.json) binds the
integration run and Docker release to the same Atomic source digest and dependency
revisions, and records the open gates. The `--require-cutover-ready` check returns
exit status 1 as expected.

## Qualified candidate

- Atomic qualified revision: `6ec5f126e987d7e2c7a9058d490f71c7260c6598`, rebased onto
  upstream `c9c7c6bf`; tested source digest
  `350bd1e5ed7ff8b87f6ead8c5afdb9307042e004684aaac0f207dbc8eaf1b241`.
- Loom client and Airlock adapter pins:
  `95bd8c62cd6cda3d006cb2cf9a7ec00c20d5c281`.
- Airlock pin: `934eeffffce1f92772a0ddc1a20823524cc84de6`.
- Local image: `atomic:atomic-s7c-baa9004b92`, immutable ID
  `sha256:1392665fa48b2f46893e99de1d3589ec52a26914822816ba3b77c6aef13943f2`.

Reports record Git HEAD at qualification time and digests of the tested files.
The Loom harness digest includes its working-tree changes at that point. No image
was published or deployed.

## Results

| Check | Result |
| --- | --- |
| Pinned cross-service contracts | 64 Atomic + 22 controller tests passed |
| Required Atomic precommit | 1244 core, 372 web, 117 controller, 6 billing passed; 1 excluded |
| Module boundaries | Passed |
| Accounting recovery | Four fresh Atomic VMs, Loom outage/restart; holds retained until usage is priced; repeat settlement unchanged |
| Cohort recovery | Three fresh Atomic VMs; generation/publication ownership and exact commands survive routing rollback; restore fences retained |
| Release | Docker build, nonroot writable state, all migrations on an empty database, cohort rollback/CAS/drain release commands passed |
| Evidence tooling | Three acceptance-index tests and four corpus-intake tests passed |
| Owned containers/networks | Cleaned up |

[integration-report.json](integration-report.json) and
[release-report.json](release-report.json) retain source identities and successful
steps. Focused and restart logs are alongside them. [local-checks.json](local-checks.json)
retains full-suite totals and hashes of the larger build/migration/precommit logs,
which remain at the recorded local `/tmp` paths.

[cohort-drain.json](cohort-drain.json) intentionally remains blocked: two accepted
jobs still have pending commands and unrevoked fences after routing rollback.
The test does not manufacture completion to make the drain green. Separate
contracts check terminal-job cleanup, unsettled calls, credit release, account
scoping and direct restore rejection under expired but unrevoked grants.

The release probe uses unlimited billing on an empty database; the accounting
restart drill separately exercises the real billing adapter and its pricing
cursor with explicit synthetic receipts. Neither substitutes for paid-provider
accounting or a real Kubernetes stop observation.

## Main revalidation

The final run includes upstream Fly.io runtime support, team workspaces,
removal of managed workspace hosting, and account consolidation. The Airlock pin
contains main's required Fly.io fixes. Focused contracts, full precommit, restart
drills and Docker smoke checks were rerun on the combined committed source.

Concurrent branches introduced duplicate migration versions. The existing Loom
recovery migration retains `20261104090000`, and the account consolidation retains
`20261105090000`. The workspace-owner drop now runs idempotently at
`20261106090000`; the new cohort migration follows at `20261107090000`.
Both the integration harness and production release passed fresh migrations.
This is regression coverage, not live Fly.io provider qualification.

## Reproduction and boundaries

See the [operator runbook and caller audit](../../../archive/design/s7c-readiness.md) for
commands and interpretation. This run used `/tmp/docker-buildx-s7b`, the existing
standalone Buildx v0.29.1 binary, checked against its retained release checksum
`7d2d7d6d4680aa349614965aaa33ccec43f1a9a21e908a5ce4cb6adfa5ad5141`.

S7b still requires complete recorded-history replay, cleanup evidence from the
intended provider environment and actual provider usage/cost receipts. The caller
audit also retains publication rollback and direct version restore as explicit
legacy dependencies. No production cohort was enabled, no production drain was
performed and no legacy orchestration was deleted.
