# S7c rollback and restore qualification — 2026-10-06

The isolated rollback and restore slice is qualified. Production cutover and
legacy retirement remain blocked. [acceptance.json](acceptance.json) binds the
integration run and local release image to the same Atomic source.

## Candidate

- Atomic commit: `01ce8c07ab9d4230c6db2841218978613ecec788` (rebased onto controller cleanup `93ad1d86`).
- Atomic source digest: `e648a2c4db732671536902c9eb539f6dc54c755e720250b92719ffc9fd8b8014`.
- Loom client/adapter: `95bd8c62cd6cda3d006cb2cf9a7ec00c20d5c281`.
- Airlock: `934eeffffce1f92772a0ddc1a20823524cc84de6`.
- Local image: `atomic:atomic-s7c-afb5f7897e`.
- Immutable image ID: `sha256:fbd25e1a5b809f311fed0d245bb0924dbe70d47d9412e0674a81a803310ca473`.

No image was pushed or deployed. Reports record the committed Atomic source tested below.

## Evidence

| Check | Result |
| --- | --- |
| Focused contracts and cache/preview regressions | 130 Atomic + 22 controller passed |
| Full precommit | 1255 core, 373 web, 87 controller, 6 billing passed; 1 excluded |
| Restart recovery | Two-VM restore, three-VM cohort, four-VM accounting/outage drills passed |
| Release | Build, nonroot state, fresh migrations and release controls passed |
| Evidence tooling | Seven Python tests passed |

The focused contracts exercise both new workflows through a separate Loom VM,
using real Atomic source/checkpoint/deployment writes with a synthetic Airlock
provider and controller. They cover duplicate requests, lost product replies,
stale targets and live pointers, corrupt preview artifacts, competing requests,
cancellation, builder suspension, runtime repair and unresolved cleanup. A failed
runtime repair retains the receiver floor and blocks legacy mutation.

The full required `mix precommit` suite and module boundaries passed, including
the browser restore flow and LiveView refresh/cancel coverage. The focused log
and exact report are retained here; hashes and local paths for the larger suite,
build and migration logs are in [local-checks.json](local-checks.json).

[restore-seed.log](restore-seed.log) and [restore-verify.log](restore-verify.log)
prove recovery in a fresh VM after committing the restore receipt and deleting
all local caches. Recovery returns the same version despite cancellation and
disabled routing, without appending another checkpoint. This drill creates no
sandbox and deliberately leaves stop-proof obligations unresolved.

The three-VM cohort drill retains all four kinds—generation, publication,
rollback and restore—across routing rollback and another restart. Its
[drain report](cohort-drain.json) intentionally retains four pending requests and
unrevoked floors. The four-VM accounting drill includes a Loom outage/restart
and confirms idempotent pricing/hold settlement using synthetic usage receipts.

Regression checks also fixed cache cleanup deleting readiness markers belonging
to another active rebuild, and scoped borrowed-preview stop assertions to the
session owned by each test.

The release passed its Docker build, nonroot writable-state check, fresh
production migrations and release cohort/control/drain commands. Seven Python
evidence-tooling tests passed. Owned containers and networks were removed.

## Remaining boundary

Only version-two selected isolated cohorts route rollback and restore to Loom.
Previously accepted owners remain unchanged. The synchronous restore API,
Atomic-owned jobs, and preview cache synchronization retain legacy leases during
coexistence. The UI's product restore itself is a durable job; cache refresh
runs only after its product writer has retired.

Real recorded-history parity, provider cleanup/cost receipts, production drain
and the remaining compatibility-caller audit are still required. A green fixture
run never enables production or authorizes deleting legacy orchestration.

Reproduce using the [operator runbook](../../../archive/design/s7c-readiness.md). The local
build used `/tmp/docker-buildx-s7b`; integration and release were run serially to
avoid disturbing browser network checks.
