# Atomic cancellation and recovery

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

Cancellation now distinguishes permission to start from permission already used.
Loom serializes worker start and cancellation under the same durable writer lock.
If no start acknowledgement exists, cancellation stores a correlated no-start
receipt and releases the operation reservation at zero usage. A delayed claim or
start cannot reopen the operation. Echoing that service-owned receipt through the
worker completion API returns an idempotency conflict; it cannot create or replay
a worker completion. Once start has been acknowledged, cancellation
alone never proves that a process stopped.

## Cleanup and terminal state

For started work, Atomic retains its operation record, scoped receiver fence and
worker journals. The Airlock adapter must obtain an authoritative session-stop
receipt. Loom refuses to reconcile a terminal result while that attempt's runtime
binding remains prepared or running. Lease expiry and a provider `not_found`
response are not substitutes for cleanup evidence.
During a cancellation grace period, a recorded completion also waits for that
stop receipt. If grace expires first, the attempt remains uncertain for explicit
reconciliation.

Atomic's worker supervisor periodically retries blocked execution recovery and
saved completion delivery for its own durable bindings. Recovery inspects the
original operation; it never repeats the product callback. The default interval
is five seconds (`recovery_interval_ms`). Missing authority, unavailable services,
unknown provider cleanup and unresolved product effects remain blocked.
Claim-only waiters yield their local worker slots when saved recovery becomes
runnable. If cancellation arrives between start acknowledgement and the first
heartbeat, recovery inspects the original intent without repeating start or
executing the product callback.

There are two additional no-session proofs. Cancellation before Atomic admission
writes a non-runnable tombstone under the same lock as admission. After Atomic
admission, a missing Loom runtime preparation plus revoked execution authority
proves that a delayed executor cannot provision a sandbox. Any acquired receiver
and service leases are retired before that operation can complete.

Once cleanup is known, Atomic recovers any committed product receipt, reconciles
an interrupted rollback, revokes its writer floor and stores the completion.
A committed effect remains recorded even when cancellation wins at the workflow
level. New product writes and late failure projections are rejected after the
Atomic cancellation request.

## Durable relay

The relay drives an existing cancellation request through observations:

1. Persist and deliver the workflow cancellation command.
2. For a suspended uncertain attempt, request effect cancellation if its remote
   cancellation intent is absent.
3. Wait for a recorded completion and stopped runtime, then persist and deliver
   reconciliation for that exact attempt.
4. When every attempt is settled and all runtime bindings are stopped, explicitly
   cancel the suspended workflow. This retires remaining steps without resuming
   or retrying execution.

Only one lifecycle command is pending for a binding at a time. Transport failure
replays the exact command identity and body. A stale revision gets a replacement
only after a newer authoritative observation; its rejected predecessor is marked
superseded for drain accounting. Interrupted inspections can be retried within
Loom's existing check limit. A successfully observed but uncertain result is not
polled into a fabricated terminal result.

Generic suspended cancellation also checks child workflow obligations. A parent
cannot use an empty local attempt list to retire an unresolved child.
After service restart, the cancellation API uses these durable checks directly;
retirement does not require starting a workflow coordinator or resuming its tasks.

## Accounting and drain

Provider-call reservations remain authoritative. An operation's zero aggregate
cost does not erase an outstanding provider call. Late authenticated usage is
captured against the original call identity; identical replay cannot double
charge, and conflicting reports are rejected. Unknown provider quantities still
require reviewed evidence through the existing accounting recovery path.

Atomic only releases credit holds after operation completion and settlement of
all associated gateway calls. Drain includes terminal requests with outstanding
cleanup, usage, receiver fences, command delivery or projection cursors. Historical
superseded revision conflicts are not outstanding delivery obligations.

The additive Atomic migration is `20261108090000`. It permits durable `reconcile`
and `cancel_effect` commands and the `superseded` command state. Downgrade cannot
discard these records to make an older schema fit.

## Qualification

Run the focused contracts and full checks sequentially against fresh disposable
databases. Finish other Docker lifecycle activity before the Atomic browser suite:

```sh
ERL_FLAGS='+S 4:4' python3 scripts/check_postgres_engine.py --output /tmp/loom-cancellation-engine-new
ERL_FLAGS='+S 4:4' python3 scripts/check_postgres_server.py --output /tmp/loom-cancellation-server-new
python3 scripts/check_atomic_release.py --output /tmp/atomic-cancellation-release-new
python3 scripts/check_atomic_shadow.py --cancellation \
  --output /tmp/atomic-cancellation-contracts-new
python3 scripts/export_atomic_history.py scripts/qualification/parity/capture.json \
  --output /tmp/atomic-cancellation-corpus-new
python3 scripts/check_atomic_parity.py /tmp/atomic-cancellation-corpus-new/manifest.json \
  --precommit --output /tmp/atomic-cancellation-parity-new
```

The Atomic runner retains a
`cancellation.json` report when the cancellation tests run. Tests cover unclaimed
work, provisioning and running sessions, worker restart with withheld stop
evidence, duplicate completions, stale cancellation commands, receiver fencing,
and final drain. HTTP tests additionally cover service restart and late usage
settlement without redispatch.

The session provider and receipts in these tests are synthetic. This closes local
behavioral and recovery contracts; real-history parity, live-provider cleanup and
cost evidence, and production rollout remain separate acceptance gates.

Retained results and source identities are indexed in the
[cancellation qualification report](../../internal/qualification/s7-cancellation/README.md).
