# Packaged service and remote-worker qualification

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../README.md) and
> [current status and roadmap](../internal/roadmap.md). Original evidence and limits remain below.

Historical base below: 2026-10-05, S1f + S2a, single PostgreSQL owner.
The S2b section at the end updates supported discovery, capacity and restart behavior. This is not an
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

At the S2a checkpoint, S2b remained: bounded global worker discovery/registration/routing, automatic
reattachment designed against explicit recovery, worker process supervision,
separate execution capacity and cancellation cleanup qualification, plus W15 trace
propagation. W4 fairness, W5 stable-call accounting, W6 resource fencing and W7
Airlock remain separate programme gates. No production integration or migration
was performed by this slice.

## S2b: discoverable supervised workers

The [S2b design](design/worker-fleet-plan.md) updates the historical limits above:

- Seven worker methods and 57 HTTP operations, including bounded scoped discovery
  by operation/version; no application-provided workflow ID is required by the runtime.
- Schema 10 indexes remote candidates and held reservations, with transactional
  schema-9 backfill for inline/split records and no host-atom interning.
- Remote attempts use a separate finite admission ceiling (default 64) and preserve
  uncertain reservations without occupying local execution slots.
- `Loom.Client.Worker.Runtime` supervises bounded callback sessions and independent
  renewal, with an exclusive persistent JSON journal. An interrupted execution
  intent invokes receipt inspection only; callback failure remains blocked.
- Eligible remote-only workflows opt into same-attempt coordinator reattachment;
  current authority, compatible registrations and valid leases remain required.
  Default recovery and expired/uncertain/incompatible cases remain explicit.
- Cooperative cancellation has bounded grace. Only verified observed cleanup
  settles cancellation; forced callback termination leaves uncertainty.

The HTTP suite includes global scope/operation routing, independent local progress,
remote saturation, worker restart without duplicate execution, callback failure,
cleanup, revoked reattachment authority, real lease expiry with retained admission,
changed operation contracts and disabling reattachment. The cold process profile
adds two server VMs and two supervised worker VMs to the historical profile. It kills
both coordinator and worker around a durable effect and exercises receipt recovery,
coding/text dependency progress and cleanup.

Static trusted adapter registration supplies operation routing. Dynamic worker
presence/inventory and W15 trace propagation remain S2c. Named pools/fairness (W4),
stable-call usage (W5), resource fencing (W6), Airlock (W7) and Atomic migration are
separate future slices. The journal requires Linux flock/cat and persistent local
storage; it qualifies process crashes, not arbitrary storage/power failure.

### S2b native regression evidence

`/tmp/loom-worker-fleet-engine-20261005-2/report.json`: **passed**, base revision
`c01fd459bdd627be26f5d921064acbf91643e1c0`, source SHA-256
`b1952a28c0699a409b29095a3bad155be71812766f1ebd6f0a43086bef10425e`.
Foundation/TLS, store, engine, fresh-VM and large-payload checks passed, including
one lost store COMMIT reply and three withheld engine COMMIT replies. Native parity:
**199 tests passed**, with 189 PostgreSQL instance fixtures. SDK: **81 passed,
2 skipped** (separate optional profiles). Disposable database cleanup passed.

Use `scripts/check_postgres_engine.py` for the native suite: plain `rebar3 eunit`
does not initialize its required PostgreSQL fixtures. An existing continuation
boundary fixture was corrected to inspect its guard directly after deliberately
corrupting a definition; requesting a public digest of that invalid definition
was the original test failure. Engine guards were retained.

The only source change after this engine run is the service pool-loss test assertion:
the fault injector accepts either successful removal or already-removed when the
host's monitored cleanup wins the race. It still requires host, listener and instance
shutdown. The final service profile below includes that assertion.

### S2b final service evidence

`/tmp/loom-worker-fleet-pg-20261005-5/report.json`: **passed**, base revision
`c01fd459bdd627be26f5d921064acbf91643e1c0`, source SHA-256
`e037d30674bc8ab56be16940216abbfec74df55be22e7a42fa411f136851765e`.
All **55 PostgreSQL HTTP tests**, schema upgrade/rollback/backfill/index checks,
release and independent-worker process qualification, source-fingerprint stability
and database cleanup passed. The process profile uses **five server VMs, six manual
worker VMs and two supervised worker VMs**. It verifies both historical explicit
recovery and opt-in same-attempt reattachment, hard worker loss after effect recording,
receipt-only recovery without duplicate fixture effects, workflow-independent
coding/text execution and observed cancellation cleanup.

The independent client suite passed all four tests; focused ETS fleet tests passed.
Architecture boundaries, generated OpenAPI freshness and OpenAPI 3.1 validation
(57 routes), Python syntax, Elixir formatting and diff whitespace checks passed.
The engine and final service reports identify their exact source candidates above;
Markdown changes are excluded from their fingerprints. No production database,
Atomic repository or deployment was changed.


## S2c/S3 execution profile — 2026-10-05

The [integrated delivery record](design/s2c-s3-delivery.md) supersedes the earlier
surface inventory and primitive limitations for this batch. The implementation adds
schema 11, dynamic worker presence, optional standard tracing, bounded loops,
named signals, native child joins, stable-call usage and fenced resource handover.
It has 67 HTTP operations. Public usage and supported bounds are in
[execution primitives](../execution-primitives.md).

Final qualification is recorded with source fingerprints in the delivery record.
The cold fixture now includes restart during a later loop iteration, durable usage,
waiting/approval/publish and trace recovery links. Product-side PostgreSQL tests
combine verified child execution with stale-writer rejection and release tombstones.
The single-owner topology, host-owned receipt verification and later production
integration/restore work remain explicit limits.
