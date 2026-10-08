# Executable Atomic parity checkpoint

## Rebased main validation

Before pushing, Atomic main advanced with the Sprites removal and an Airlock
dependency update. The parity changes rebased cleanly as
`8b4470c0b03e3e59542450e191347d3453dcc14e`, on top of
`450440fffd80c14030deb4ebebd09f574b3e8cf4`. The rerun's
[execution report](rebased-main/execution-report.json) and
[parity report](rebased-main/parity-report.json) retain the current evidence.

Precommit passed **1,725 tests**, with one excluded; upstream removed one test.
Architecture checks passed. Parity remains eight matches and the same queued
cancellation difference. Atomic's source digest is now
`5e2ad49acf0717b361e1715dc47eb318fc42bc52e81973cf2c9bf20c01bd3f40`,
and Airlock is pinned to `139a1c1a7ff05dfada55d2aea3ae736c2594d309`.
Loom source and client/adapter pins are unchanged. The earlier checkpoint below
is retained with its original source identities.

The [rebased release report](rebased-main/release-report.json) also passed on
that same Atomic source digest: local image build, nonroot writable state,
fresh migrations, release controls and cleanup. Its immutable image ID and
dependency pins are recorded in the report. No image was pushed.

## Initial checkpoint

Qualification of the working trees based on Loom
`66eddc74b2fa6fd1831970331847b7223d4e1b69` and Atomic
`01ce8c07ab9d4230c6db2841218978613ecec788`.

The capture exporter and offline replay now execute the real legacy and native
Atomic paths and compare their product observations. **Eight of nine synthetic
cases match. The parity command correctly exits 1 for queued cancellation.**
This is executable regression evidence, not acceptance of real production
histories or permission to cut over.

| Case | Result |
| --- | --- |
| Resumed conversation after worker restart and private-cache removal | Matched |
| Conversational no-change | Matched |
| Queued cancellation | Different |
| Verified generation | Matched |
| Successful repair | Matched |
| Exhausted repair | Matched |
| Restore and preview-cache synchronization | Matched |
| Publication and rollback | Matched |
| Rejected publication | Matched |

For cancellation, legacy reaches `cancelled`; the native Atomic projection
remains `running` with `unresolved: true` while Loom is suspended. An unclaimed
remote operation retains cancellation uncertainty pending reconciliation. The
report preserves this discrepancy; it does not infer a terminal outcome from a
cancellation request.

Replay exposed two conversation defects, fixed in this working tree: native
capture and persistence now use the canonical backend identity, and generation's
app refetch cannot resurrect a bare provider session ID instead of using a
verified conversation checkpoint. Repair, exhausted repair and follow-up
observations now agree with the legacy path.

## Verification and retained evidence

- [Parity report](parity-report.json), [exact differences](differences.txt) and
  [observations](observations.json).
- [Execution report](execution-report.json): owned fresh databases, independent
  Loom service, pinned client, parity execution and cleanup passed.
- Atomic `mix precommit`: **1,726 tests passed**, one excluded; this includes four
  replay-boundary tests. `mix atomic.boundaries` passed.
- Python evidence checks: **16 tests passed**.
- [Release report](release-report.json): local image build, nonroot writable
  state, fresh production migrations, release controls and cleanup passed on the
  same Atomic source digest.
- [Local artifact hashes and check totals](local-checks.json) retain references
  to the full local precommit log and generated legacy capture.

An earlier full run failed an existing lost-completion workflow test alongside a
wall-clock discontinuity that expired its deadline. The subsequent full run
passed with unchanged source. The failed log hash is retained in
`local-checks.json` as well as the passing log hash.

The Atomic source digest is
`04bd83548aedddaea7d22034571e3bd97043abe73fcd74ad605c56eeb4eca70e`.
The Loom source digest is
`2f547ac79024b73cfc27fd0430a1e4fe3aa9727bde84d264ad26d4412c9193ef`.
Client and adapter remain pinned to
`95bd8c62cd6cda3d006cb2cf9a7ec00c20d5c281`; Airlock remains pinned to
`934eeffffce1f92772a0ddc1a20823524cc84de6`.

The local release image is `atomic:atomic-s7c-a396483f54`, immutable ID
`sha256:bbf85a62eb81d806714330a7bcd91e32c6aa841402c9beb955795e81442a0b2d`.
The image was not pushed.

See the [runbook](../../../archive/design/atomic-parity.md) for reproduction, supported
recording format and the comparison boundary. The exporter packages already
collected, reviewed captures; it does not install a live production recorder.
Verifier results and provider responses in this corpus are synthetic data. No
paid provider calls, production routing changes or deployments were performed.
Real-history parity, real provider cleanup/cost evidence, queued-cancellation
reconciliation and the remaining rollout/drain gates are still open.
