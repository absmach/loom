# Cancellation, recovery and drain qualification — 2026-10-07

The isolated cancellation slice is qualified across Loom and Atomic. All nine
synthetic parity cases match. Production cutover, live-provider evidence and
legacy retirement remain open.

## Candidate

These reports identify working-tree candidates by source digest; the base
commits alone do not contain the changes.

- Loom base: `29649b01c3d3dfec56e220aa7da0eeb9e55173ef`.
- Loom source: `363a9b539de09c5d3142d72f3ae797715c2f226d14e6355924106fc707de9057`.
- Atomic base: `8b4470c0b03e3e59542450e191347d3453dcc14e`.
- Atomic source: `483c17d985c585032695637b2d740c3937ea36e78871d6f6be4ab37284d3c99e`.
- Atomic client and adapter pin: `95bd8c62cd6cda3d006cb2cf9a7ec00c20d5c281`.
- Atomic Airlock pin: `139a1c1a7ff05dfada55d2aea3ae736c2594d309`.
- Local image: `atomic:atomic-s7c-58b2bae3c9`.
- Image ID: `sha256:34451a0528cef6628ef37ad8f6442393d1d4ad03a2bd595f8415875580dfe086`.

Atomic integration and release qualification use identical source digests and
pinned dependencies. The Loom HTTP and cross-application adapter checks use the local
Airlock candidate recorded in `server-report.json`.
No image was published or deployed.

## Results

| Check | Result |
| --- | --- |
| Executable parity | 9/9 synthetic cases matched |
| Cancellation service recovery | Unclaimed, provisioning and running cases reach cancelled with clear local drain |
| Atomic full precommit | 1270 core, 373 web, 87 controller, 6 billing passed; 1 excluded |
| Focused Atomic cancellation/recovery | 35 passed, including three worker-recovery regressions |
| Atomic module boundaries | Passed |
| PostgreSQL engine | Storage, lost COMMIT reply, ownership, fresh VM and payload checks passed |
| Native PostgreSQL regression | 200 tests passed |
| PostgreSQL SDK | 81 passed, 2 skipped |
| PostgreSQL HTTP | 99 passed, 5 excluded |
| Cross-application adapter and service host | Passed, including cold-process restart |
| Evidence tooling | 16 Python tests passed |
| Release | Build, nonroot state, fresh migrations and control/drain probes passed |

The broad runs use disposable databases and retain successful cleanup results.
The final Atomic/browser run follows the PostgreSQL runs and release build;
our database and release lifecycle operations finish before the browser suite.

## Behavioral evidence

[cancellation.json](cancellation.json) records all three cancellation scenarios.
Unclaimed work creates no sandbox or Atomic operation record. Provisioning and
running work create exactly one sandbox, survive a worker supervisor restart,
and remain unresolved while stop evidence is withheld. Once evidence arrives,
recovery completes the original operation, retires the receiver floor, reconciles
the exact attempt, explicitly cancels remaining steps, and clears local drain.
Duplicate completions retain the same receipt; conflicting completions fail.

[http-tests.log](http-tests.log) additionally covers start/cancel serialization,
rejection of delayed starts, and a completion that cannot resolve a still-running
runtime. Two additional regressions cover cancellation with a nonzero grace
period: a prepared runtime must stop before settling, and a running runtime that
outlasts grace remains uncertain until cleanup and reconciliation. Both reproduced
the premature-settlement bug before the guard fix. Normal active completion and
existing cooperative cancellation contracts also passed. A delayed worker echoing
the exact service-owned no-start proof receives
a stable `409 idempotency_conflict`; it cannot replay a nonexistent worker receipt
or turn cancellation into an HTTP 503. A separate PostgreSQL case restarts the
service twice, cancels a
reconciled workflow without a live coordinator, preserves an outstanding provider
reservation despite aggregate zero usage, then settles it from the original late
receipt. Duplicate usage cannot double charge, conflicting usage is rejected,
and cancelled work is not redispatched.

The full Atomic checks include receiver and product-effect fencing, committed
receipt recovery, publication rollback repair, cancellation command outage replay,
stale-revision replacement, and UI/browser regression coverage. New worker-recovery
regressions verify that waiting pool claims yield the only local slot to saved
completion delivery, a cancelled acknowledged start recovers only by inspection,
and an unrequested starting recovery stays blocked. The first two close stalls
found during the resumed review. The exact focused run is retained in
[focused-contracts-report.json](focused-contracts-report.json).

[parity-report.json](parity-report.json), [observations.json](observations.json)
and [differences.txt](differences.txt) retain the comparisons. The earlier queued
cancellation mismatch is closed without normalizing suspension into cancellation.
All supplied histories and stop receipts remain explicitly synthetic.

The exact execution, PostgreSQL and release reports are retained here. Hashes and
local paths for larger logs are listed in [local-checks.json](local-checks.json).
See the [recovery runbook](../../../archive/design/atomic-cancellation.md) to reproduce them.

## Interrupted and failed runs

The prior engine run was interrupted before the native/SDK checks completed.
Earlier attempts included a native measurement burst timeout and a browser
`ERR_NETWORK_CHANGED` failure while Docker lifecycle checks were running.
Those results remain failed or interrupted; they are not counted as passes.
The resumed checks run sequentially on fresh owned databases, with no source
changes during each qualification. The engine and HTTP runners use
`ERL_FLAGS='+S 4:4'`; test limits and assertions are unchanged. The
[measurement diagnostic](measurement-diagnostic.json) passed all seven tests with
approximately 17-second bursts inside the existing 80-second bound, and 15 SQL
samples showed no deadlocks or blocked sessions. A runner-only edit occurred
during that diagnostic, so it is explicitly not same-candidate qualification;
the subsequent full engine run passed on the frozen source. The idle database
left by the interrupted run was identified from its original log and
[removed after confirming no clients](interrupted-fixture-cleanup.json).
The no-start receipt echo regression passes in both the local worker and HTTP
suites. The local worker suite passed nine tests
(two PostgreSQL-only cases excluded and covered by the HTTP database run).

## Deployment and acceptance boundary

Apply Atomic migration `20261108090000` before deploying the relay changes, and
deploy the corresponding Loom service changes. Existing client and adapter pins
remain sufficient; updating Atomic does not update the separate Loom service.
Keep durable journals, receiver floors and provider reservations until their
obligations settle.

Real recorded-history parity, authoritative cleanup in the intended provider,
actual provider usage/cost comparison, production cohort drain and the remaining
legacy-caller audit are still required. Clear local fixture drain does not
establish production readiness or authorize legacy deletion.
