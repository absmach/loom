# Packaged service and first remote-worker qualification

Date: 2026-10-05. Scope: S1f + S2a, single PostgreSQL owner. This is not an
Atomic cutover, fleet/HA release, transactional resource fence or scale benchmark.

## Delivered contracts

- `Loom.Server.Host`: runtime pool, named instance and HTTP supervision, with
  whole-host shutdown on pool/instance loss and deliberate restart thereafter.
- Releasable `examples/service_host`, immutable fixture registries and separate
  application/worker credentials; explicit schema deployment.
- Engine-owned remote mailboxes, admission/budget conservation, durable claim/start,
  monotonic heartbeat receipts, frozen completion and cancellation intent.
- `Loom.Workers`, `Loom.Client.Worker`, six worker-only HTTP routes, role isolation
  and native per-action permission, including original execute/retry/repair grants
  before claim/start/renewal. Completion and accounting still need native verification.
- Continuous live dependency progress and explicit inspection/resume after restart
  or expiry. Attempt/generation identity is frozen by the engine; stale claim or
  changed completion cannot replace accepted evidence.
- 56 documented HTTP operations: the previous 50 plus six worker operations in a
  separate client module. The existing 51-method main facade remains covered.

## Evidence

The first candidate passed the complete PostgreSQL server suite (45 tests) and the
release/worker process qualification. The final authorization review additionally
made renewal share the engine's original execute/retry/repair grants and added
revocation, null-output and generation-injection assertions.

Final report: `/tmp/loom-worker-host-pg-20261005-2/report.json`.
Base revision: `fead739b9c7a10be10471edcae8263118a1ebca6`.
Source SHA-256: `60fc7e98aa8c69b094be24593aaad74ad80f7c656ff77ca6dbff28c4b6a8e1a2`.
Final result: **passed**, all 45 PostgreSQL HTTP tests, the release/worker process
qualification and database cleanup. The runner fingerprints source before and after,
owns a unique Compose database,
and retains logs/reports while deleting its database project. Markdown is excluded
from that source fingerprint. Acceptance status is recorded in the final report.

The process test builds an OTP release, runs three cold server VMs and six worker
VMs using only the independent client. It kills the coordinator twice, replays
submission and retained events, records late completion without resuming, verifies
completion replay after another restart, then explicitly inspects/resumes. Two
deterministic coding/non-coding workflows complete with four unique effect artifacts.
The fixture owns these local artifacts; it neither runs a model nor touches a
product database. Deliberately replayed completion replies test receipt recovery;
this is not a general proof that arbitrary external effects execute exactly once.

The HTTP suite additionally exercises credential isolation, wrong actor/claim,
revocation, heartbeat replay/stale sequence, real 30-second lease expiry,
cancellation intent, late evidence, and packaged-host pool-loss shutdown. Expected
error logs from the pool-loss test are deliberate fault injection. Initial release
compilation reports the existing epgsql deprecated `catch` warning under OTP 29.

Independent checks: client suite (2 tests), native SDK regression suite (78 passed,
5 skipped), architecture boundaries, OpenAPI freshness/validation, formatting and
warning-free project compilation. The native SDK skips are its pre-existing optional
profiles; PostgreSQL service tests run under the dedicated fixture above.

## Supported limits and next work

The [worker design](design/remote-worker-lifecycle.md) defines the failure matrix.
There is one claim per attempt, no automatic reassignment, a fixed 30-second lease
bounded by the original deadline, per-known-workflow pending discovery and one
existing local worker slot per waiting remote attempt. A returned historical receipt
is not fresh permission beyond its deadline. Worker hosts must retain effect identity
and completion payload and stop beginning effects when renewal fails.

S2b remains: bounded global worker discovery/registration/routing, automatic
reattachment designed against explicit recovery, worker process supervision,
separate execution capacity and cancellation cleanup qualification, plus W15 trace
propagation. W4 fairness, W5 stable-call accounting, W6 resource fencing and W7
Airlock remain separate programme gates. No production integration or migration
was performed by this slice.
