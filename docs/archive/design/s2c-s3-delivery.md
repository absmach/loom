# S2c and S3 integrated delivery

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

**Status:** Delivered and qualified for the bounded single-owner profile.
**Date:** 2026-10-05. **Starting revision:** `0e9424a`.
**Scope:** S2c, W3, W5 and W6 from the completion programme. Dedicated agent
authoring tools follow the infrastructure milestones.

## Decisions

Worker presence is ephemeral observation, separate from durable execution leases.
An instance retains at most 1,024 identities and 64 per exact credential scope.
Announcements expire after 30 seconds and are discarded after 60 seconds. Exact
sequence replay returns the original receipt without extending freshness. A new
process session replaces a stale session; neither registration nor reported
operation support grants execution authority. Restart clears presence, and workers
announce again. The existing claim protocol continues to decide execution.

Tracing uses the standard OpenTelemetry API, with the optional SDK/exporter owned
by the host. Only a validated version-00 W3C traceparent crosses Loom boundaries.
Baggage, prompts, credentials, business payloads and arbitrary attributes are not
exported. The first accepted workflow stores correlation outside the submission
digest. Dispatch persists a child correlation with its attempt; recovery inspection
uses a link. Export must use a bounded asynchronous batch processor, not synchronous
network export inside workflow or storage callbacks. Traces are not effect evidence.

Bounded generate/verify loops lower once into a finite graph of ordinary operations.
The source definition remains immutable in the original submission, and the expanded graph is retained with
lowering version 1 and explicit iteration/phase metadata. Total expanded steps must
fit the existing 256-node graph bound and the submitted step limit. Advanced expanded
definitions also fit 256 KiB / 4,096 traversal nodes, preventing input duplication
from overflowing the private storage envelope. Plain-DAG payload limits are unchanged. Each dispatch
uses ordinary attempt identity, reservation, current authorization and recovery.
After satisfied verification, remaining iterations complete without dispatch or
new reservations. Repair admission reuses the existing evidence, repeated-candidate
and no-progress controls. A final repair verdict fails the loop; it cannot publish
an unchecked candidate. Products still define and attest verification meaning.

Named waits consume one authorized signal after dependencies complete. The first
wait transition commits an absolute deadline, bounded by the workflow deadline.
Signal receipt, payload, task completion and event share a transaction. Late signals
cannot win after the deadline, even if the timer is delayed. Exact command replay
does not consume a second signal. Restart does not reset the deadline. Existing
evidence-bound approval gates remain the mechanism for product approval decisions.

Child orchestration creates stable child submissions, joins terminal outcomes and
propagates cancellation without treating unknown child effects as cleaned up.
Descendant reservations count against every ancestor's original budget. Trees are
bounded to 1,024 steps, 64 children and depth 8. Existing diagnostic child links
remain separate. Child outputs must fit both 4 KiB and the parent output limit.

Per-call usage reserves before a billable call, binds stable call identity to
the original attempt, captures host-authenticated receipts idempotently and retains
unknown liabilities. Each attempt retains at most 128 calls. The settlement,
reconciliation and restart paths derive charges from the same call ledger. Tokens and integer execution units are infrastructure accounting;
product pricing, Stripe and financial postings remain outside Loom. Captured
overruns must remain visible and block further admission, never be discarded to
make the ledger fit its reservation.

Resource handover advances a durable fence, revokes the previous grant at the
product store and activates only after that store acknowledges the new fence.
The receiver consumes activation with an exact compare-and-set and keeps release
tombstones so historical replies cannot reactivate a revoked fence. The
product checks the active fence transactionally with each mutation. Expiry or local
process death alone cannot prove an old external writer stopped. Restoring an old
Loom database cannot establish an authoritative new fence; W13 remains the broader
restore/reconciliation workstream.

## Qualification checklist

- [x] Presence scope, per-worker visibility, bounds, expiry, replay and restart.
- [x] API → dispatch → cold worker → downstream tracing, recovery links, sampling,
  malformed input, exporter loss/saturation, measured overhead and bounded retention.
- [x] Loop satisfaction, exhaustion, no progress, repeated candidates, registry and
  expanded graph bounds; cancellation and restart between iterations.
- [x] Signal timeout/race, duplicate/conflicting commands, revoked authority and
  restart with the original deadline and signal payload.
- [x] Child join/failure/cancel/restart and ancestor budget conservation.
- [x] Stable-call concurrent reservation, token ceilings, duplicate/out-of-order
  settlement, capture failure and late authenticated evidence.
- [x] Lease handover, lost acknowledgments and transactional stale-writer rejection.
- [x] Integrated PostgreSQL, independent HTTP client/worker, compatibility, schema
  upgrade, documentation and source-bound qualification evidence.

No unchecked item is implied complete by the existence of a new API or fixture.

## Public contract and qualification profile

See [execution primitives](../../execution-primitives.md) and the generated service
OpenAPI. There are 67 routes, 52 main facade methods, 11 worker commands, fleet
inventory and four lease methods. The schema 9 → 11 upgrade retains the schema-10
remote-discovery backfill. Hosts explicitly migrate; no server-start migration.

The integrated cold-service fixture uses seven server VMs and ten independent worker
VMs (six manual, four runtime). It exercises hard coordinator/worker loss, retained
receipts, trace parentage/recovery links, presence restart, a child loop with four
stable provider-call captures totalling 28 units, hard restart inside the second loop iteration without another provider call,
a named wait surviving restart,
idempotent signal, evidence-bound gate and final publish. No model/provider calls
or Atomic business writes occur. A separate combined fixture joins a verified child,
waits, replaces the resource holder, then rejects the old holder's publish through
product-side PostgreSQL CAS. The same fixture checks released grants cannot revive.

The native authorization boundary reads retry, repair and ancestor evidence under
the instance writer lock before invoking host policy. Policy callbacks do not open
engine transactions. Captures include immutable reservation evidence for verification.

OpenTelemetry API 1.5 is shared by core/client without an SDK dependency. The fixture
host explicitly includes SDK 1.7. Its batch processor enforces queue limits
periodically, allowing burst overshoot; this is not a strict instantaneous memory
cap. The allowlisted file exporter is capped at 256 KiB. A slow/failing exporter
fixture invokes each operation exactly once, times out its batches, and measures
2,000 calls with tracing off/on. Exact timings are environment-specific and retained
in the HTTP test log; they are not a production latency guarantee.

Remaining work: W4 named pools/fairness; W7 Airlock and gateway integration; W8/W9
service policies; production Atomic/second-application integration; W12 durable
receipt/archive retention; W13 cross-store restore and later HA. Receiver and
provider proof verification remain host-owned. Dedicated agent-authoring tooling
continues after the infrastructure milestones, as agreed.


Cancellation qualification also pauses the scheduler while accepting a cancellation.
The remote cleanup intent/deadline now commit with the workflow's stopping state;
receipt observation reads the workflow and attempt in one coherent snapshot. This
closes the prior intermittent gap where cooperative cleanup could be prematurely
classified uncertain. Expired or genuinely unknown cleanup still remains suspended.


## Retained evidence

Candidate source SHA-256:
`6042f5e3ace77d373b5d02145a72d68f6d946db05b8db0f4394ba51027b73c24`.
Markdown and evidence under `docs/` are excluded from the runner fingerprint.
The base revision for this delivery is `0e9424a`; the qualified candidate is identified by the source fingerprint above.

- [PostgreSQL HTTP report](../../internal/qualification/s2c-s3/http-report.json): passed,
  76 tests, schema upgrade and cleanup. Full log:
  `/tmp/loom-s3-final-candidate-http/http-tests.log`.
- [Cold-process report](../../internal/qualification/s2c-s3/cold-process-report.json): passed,
  seven server VMs and ten worker VMs. Deterministic local effects and fixture
  provider receipts only; no production credentials, paid calls or Atomic writes.
- Trace overhead fixture in that HTTP run: 2,000 calls took 91 µs disabled and
  46,346 µs enabled while a slow exporter timed out. This is one test measurement
  under concurrent qualification load, not a latency SLO or a peak-memory bound.
- Standalone client: 4 tests passed. Formatting, architecture checks, OpenAPI
  freshness and OpenAPI 3.1 validation passed.

Command replay simulates lost lease acknowledgments; the cold workflow suite
additionally kills real service/worker processes. Receiver CAS qualification covers
handover and release tombstones, not automated restoration of an old production
Loom database. The latter remains W13, with admission closed until reconciled.


[Native engine/SDK report](../../internal/qualification/s2c-s3/engine-report.json): **passed**
on the same candidate fingerprint, including foundation/store gates, cold restart,
maximum accepted payload compatibility, 199 native PostgreSQL tests across 189
instances, and 81 SDK tests (two pre-existing optional profiles skipped). The fault
fixtures observed one lost commit reply and three held engine commit replies;
owned-database cleanup passed. Logs remain in
`/tmp/loom-s3-final-candidate-engine/`. The service and native reports both verify
that executable source stayed unchanged during their respective runs.
