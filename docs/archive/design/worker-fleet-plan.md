# S2b: discoverable workers and safe reattachment

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

The slice adds scoped worker discovery with operation/version routing, separate
remote admission, an independent supervised worker runtime with a durable command
journal, cooperative cancellation and opt-in coordinator reattachment. It retains
one coordinator owner and never reassigns a claimed attempt.

## Admission and discovery

Remote waiting no longer consumes local execution slots. A separate finite
`remote.max_outstanding` ceiling (default 64) counts durable remote reservations,
including uncertain effects. The existing overall outstanding and budget limits
also apply. Saturation uses existing explicit admission-denial/hold behavior; it is
not a weighted fair queue. Operation routing uses the worker's trusted adapter
registry plus native scope/action policy; self-advertised operation filters grant
no authority. S2c adds dynamic worker presence as observation only; named pools and fairness remain W4 work.

Schema 10 adds an indexed remote-attempt discriminator, backfilled from the frozen
storage encoding without loading host atoms. Discovery reads at most 64 candidate
attempts per page within the credential scope. Its keyset cursor is observation,
not a claim or authorization; every item and claim rechecks native permission.
Workers reset the cursor at the end of each live scan, so newly eligible earlier
IDs are reconsidered. No workflow IDs need to be supplied by the application.

## Coordinator reattachment

Default restart behavior remains explicit reconciliation. A host can opt in to
`remote.recovery: reattach` for newly submitted workflows; both the stored setting
and current setting must agree. Reattachment requires a compatible operation/policy
contract, an unexpired workflow, only remote operations (plus gates, waits and native child steps), current
`reattach` authority, no uncertain attempts, and valid running claims or already
recorded live results. Mixed/local workflows, expired leases, interrupted explicit
continuations and incompatible registrations use conservative suspension.

Reattachment restores task processes and watchers for the SAME attempts. It does
not allocate an attempt, reset generation, reopen a claim, replay execution or
replenish budgets. A queued admission with no dispatch intent may be activated once
using its original identity. Never-dispatched dependencies can advance under normal
current authorization. Completion is revalidated before settling the task.

## Worker runtime and recovery

The independent client supervisor owns a bounded session supervisor, callback task
supervisor, journal and discovery process. Adapter callbacks execute in tasks while
sessions renew leases. Each worker has a fixed operation/version adapter registry;
unknown adapters never execute. The worker journal is bound to endpoint and worker
name, excludes bearer secrets, and has an exclusive OS lock. The supplied journal
requires `flock`/`cat` on Linux and a persistent local directory.

Persist claim identity before HTTP, execution intent before callback dispatch, and
result before completion HTTP. Lost replies replay the exact command. A restored
execution intent invokes only an optional `recover` callback; it NEVER invokes
`execute` again. Unknown recovery remains journaled and blocked. Completed reports
are retried without re-execution and removed only after server acknowledgment.
Callback failure or forced termination is uncertainty, not cancellation proof.
Adapters must use the lease control check before beginning effects and react to
cancellation messages. Only their verified result establishes cleanup.

`remote.cancel_grace_ms` opts into bounded cooperative cleanup (default zero keeps
S2a behavior). Cancellation cannot extend the execution lease. The coordinator can
observe a verified cleanup result during that grace; expiry retains uncertainty.
External resource fencing and provider idempotency remain separate requirements.

## Acceptance

Test scope/operation routing, competing claims, finite remote admission without
blocking local work, restart with unchanged attempt identity/reservations, expired
and incompatible restart fallback, worker journal lock/conflict, callback crash,
completion replay, observed cancellation, renewal revocation, and cold coordinator
and worker process recovery. Keep historical S2a explicit-recovery checks running.
OTel propagation, dynamic fleet inventory, HA and Atomic cutover are not closed here.

## Delivery record

Implemented and qualified on 2026-10-05. The [evidence record](../service-worker-qualification.md)
links the native PostgreSQL gate (199 native tests and 81 SDK tests passed) and the
final service gate (55 HTTP tests plus separate coordinator/worker VM recovery).
Schema 10 deployment is explicit. Reattachment and cooperative cancellation remain
opt-in settings. The next S2 slice owns dynamic presence/inventory and W15 propagation;
this slice does not close the later loops, accounting, fairness, fencing or Airlock work.


## S2c/S3 follow-up

See [integrated delivery](s2c-s3-delivery.md) for bounded dynamic presence,
optional tracing, loop/wait/child reattachment and resource fencing. Cancellation
now commits each remote cleanup deadline with the workflow stopping state; watchers
read both from one snapshot. Scheduler delay cannot prematurely convert cooperative
cleanup into an unknown outcome. Actual lease expiry remains conservative.
