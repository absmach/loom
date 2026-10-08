# S4: runtime admission and recovery

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

Status: delivered and qualified for the bounded single-owner profile, 2026-10-05.
Base: Loom `0de6567`; Airlock
`40c3846dcb890d9000343a26162903d4d105ce5f` (clean checkout inspected).

## Contract

This batch combines W4, W7 and the W8 recovery needed by both. It retains the
single coordinator owner per namespace. PostgreSQL serializes pool decisions with
worker claims; additional HTTP frontends do not imply coordinator HA.

Named pools apply to registered remote operations. Trusted credential scope supplies
application and account (`tenant`); the resource component cannot acquire another
account's share. Pool configuration explicitly names up to 64 participating accounts,
their weights, a global concurrency ceiling, per-application/account ceilings and
a fixed-window admission rate. Saturation defers claims without failing the run.
The existing outstanding-attempt ceiling separately bounds admitted queue size.
Pool changes are revision-bound, authorized and replayable; lowering limits drains.

Weighted claiming considers attempts with an authorized claim request in the last
five seconds, so a disconnected consumer cannot indefinitely block others. These
readiness observations grant no execution authority. Weighted claiming chooses
among eligible queued accounts using durable smooth
weighted round robin credits. One common pool must use workers that continuously
poll every participating account and support its operations. The fairness fixture
declares identical work, persistent demand and weights 1:3; after all participants request work, over complete cycles
the claim counts must be exactly 1:3, with no more than four intervening grants.
This is fairness of admissions, not equal wall-clock resource time. Rate-window
boundaries may allow twice the configured rate in a sliding interval.

An uncertain execution retains its grant. A runtime session bound to an attempt
retains capacity even after operation settlement until authenticated stop evidence
is recorded. TTL expiry alone cannot prove a sandbox stopped. Creating-session
intent is durable before provisioning, and its deterministic session identity must
be recoverable by the provider. Unknown outcomes must never trigger fresh execution.

Airlock stays a worker library. The adapter uses its runner for session creation,
streamed command execution, workspace transfer and stop/attach inspection. The
deployment supplies command preparation, output/evidence verification and provider
credentials. Host execution qualifies mechanics only and provides no isolation.
Recovery inspects a retained receipt or stops the old session; it never reruns argv.

Gateway calls receive a stable call ID before admission. An opt-in durable host
contract reserves worst-case authorized usage before forwarding and persists usage
evidence before acknowledging capture. A bounded worker-side outbox retries exact
reports. Missing/partial provider evidence retains the reservation; it is never
converted to zero. Original reservation authority is checked on every new call.

Maintenance uses existing durable UTC schedules and overlap/misfire semantics.
Bounded sweeps reconcile known session bindings and retry usage outboxes, retaining
unknowns for later inspection. No global unscoped Airlock sweep or automatic replay
of an uncertain command is introduced. Calendar/DST, archive/restore, HA, Atomic
production cutover and W19 authoring tools keep their later programme gates.

## Acceptance

- Public SDK, independent client, HTTP capabilities and OpenAPI cover all additions.
- PostgreSQL concurrent claims cannot exceed pool/application/account ceilings;
  queue saturation, rate windows, weights, revocation and lost replies are exercised.
- Restart retains credits, grants, session identities and uncertain usage.
- Coding and non-coding Airlock fixtures exercise workspace/evidence, worker loss,
  cancellation, stopped-session proof and gateway callback failure/recovery.
- Scheduled recovery coalesces missed occurrences and refuses overlap.
- Integrated competing applications demonstrate safe capacity reclamation and
  exactly-once usage settlement. Measured limits and unresolved provider-specific
  capabilities are recorded; fixture success does not qualify every Airlock runner.

## Delivered implementation

- Schema 12 adds indexed pool admission and unique runtime-session identity. Pool
  configuration and claim decisions, fairness credits, grants and accounting survive
  PostgreSQL restart. Saturated claims return retryable `pool_waiting` without
  consuming execution authority; lowering limits drains existing grants.
- Native SDK, independent HTTP client and generated OpenAPI expose pool get/configure
  and runtime prepare/bound/status/stopped. The complete service has 73 operations.
- `packages/loom_airlock` provides execution, inspection-only recovery, durable
  gateway usage capture and bounded scheduled maintenance. The companion Airlock
  checkout adds an opt-in durable gateway host and deterministic session IDs across
  its runners. Provider calls are not retried by the bridge.
- Schedules now explicitly support `overlap: forbid`, including skipped coalesced
  occurrences and conflict responses for manual triggers. The legacy default remains
  `allow`; earlier schedules did not supply overlap prevention.
- Worker recovery prioritizes retained completion and execution records before new
  claims. Explicit recovery retries safely yield claim-only sessions, preserving
  their claim IDs. The combined fixture exposed the previous starvation case: every
  local slot could wait for pool capacity held by a blocked execution that needed
  one of those slots to recover.

The combined acceptance fixture runs 24 workflows from two applications sharing a
single-slot pool at weights 1:3. The first 16 admissions split 4:12. It interrupts
the worker and coordinator while cleanup/capture acknowledgments are unavailable,
then recovers all runs without executing any session twice. Restarted outbox sweeps
capture 24 reports in batches of 16 and 8, charge exactly 72 units, and leave zero
held grants or queued attempts. Cross-application reads remain inaccessible. The
fixture is retained at
[`cross_application_test.exs`](../../internal/qualification/s4/cross_application_test.exs) and
runs in the normal PostgreSQL HTTP qualification script.

## Supported limits and rollout gates

This delivery qualifies one coordinator owner per namespace, PostgreSQL, local
deterministic session processes and a loopback model provider. Pools admit at most
64 configured accounts and 1,024 indexed active/pending attempts; read overflow
fails closed. Journals hold at most 128 records / 16 MiB. Each maintenance occurrence
visits at most 16 session records and 16 usage records using a persisted rotating
cursor. Fairness is admission count under the declared continuously polling demand,
not a wall-clock latency or production throughput guarantee.

Deploying this adapter requires schema 12 and the companion Airlock changes. The
execution adapter stops its session before completing; long-lived preview sessions
need the generic runtime binding contract and a host-owned supervisor. Host execution
provides no sandbox isolation. Kubernetes/Firecracker ownership, stop evidence,
network fencing and real provider receipt verification need deployment-specific
qualification before production rollout. Unknown effects retain their liabilities;
neither lease expiry nor a missing callback proves cleanup or zero spend.

S5 storage lifecycle/accounting history, production Atomic migration, coordinator
HA, larger load/failure campaigns and dedicated W19 authoring tools retain their
later programme gates. This slice does not change Atomic or route production traffic.

## Retained qualification evidence

Candidate source SHA-256:
`acec71fcd2bcffc7b3ff91e44eb83e296b8357f4bbfb067a2e1a6936e4772004`.
Companion Airlock source SHA-256:
`16c915e27bb08ecb5bed10da501ad60036d79760b93411bc99f594c2c71af390`.
The acceptance artifact has its own SHA-256:
`3d2ce82dca007427c6627b4a15cced895ab3c4eb876a4e8b67dc81073e4e0aa7`.
Qualification runners check source identity before and after execution; Markdown
and reports under `docs/` are excluded from the product fingerprint. The Git base
revision alone does not identify these uncommitted candidate changes.

- [HTTP report](../../internal/qualification/s4/http-report.json): 83 HTTP tests, nine Airlock
  tests including the combined scenario, schema 9 → 12 upgrade, three fresh-VM pool
  recovery phases and disposable database cleanup passed. Full logs are in
  `/tmp/loom-s4-qualified-http/`.
- [Cold-process report](../../internal/qualification/s4/cold-process-report.json): seven service
  VMs and ten independent worker VMs passed the existing crash/replay, scoped
  discovery, tracing, cancellation, loop/accounting and signal qualification.
- [Companion Airlock report](../../internal/qualification/s4/airlock-upstream-report.json):
  296 passed, 110 excluded. Executable source in the isolated test checkout was
  compared byte-for-byte with all 95 companion candidate files. Excluded integration
  profiles are not claimed qualified.
- [PostgreSQL report](../../internal/qualification/s4/postgres-report.json): 199 native tests,
  81 SDK tests (two skipped), storage/foundation checks, fresh-VM recovery, payload
  checks and owned database cleanup passed. Full logs are in
  `/tmp/loom-s4-qualified-engine/`. Both full qualification runners used the same
  product source fingerprint.
- Independent client: four tests passed. Architecture boundaries, formatting, OpenAPI
  freshness, OpenAPI 3.1 validation of 73 operations and whitespace checks passed.
