# Remote workers: first service profile

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

Date: 2026-10-05. Historical base: S1f and S2a; single PostgreSQL owner.
The [S2b design](worker-fleet-plan.md) supersedes per-workflow-only discovery, local
slot waiting and unconditional restart suspension with scoped discovery, bounded
remote admission and opt-in eligible reattachment. Claim/effect safety still applies.

An operation registered with `dispatch: :remote` uses Loom's durable attempt as
its mailbox. No external callback runs in the coordinator. The existing admission,
budget reservation, deadline, result validation and completion policy still apply.
The registered module is a compatibility identity; remote dispatch never calls its
execute function. Workers use a separate SDK and worker-only credential.

## State and identities

The immutable intent contains instance, scope, workflow, task, attempt, operation,
generation and input digest. Worker identity comes from the authenticated context's
actor ID. One claim ID binds one attempt to that actor; this first profile never
reassigns an attempt, including an expired unstarted claim. A new attempt requires
the existing explicit, authorized retry protocol with evidence of safety.

The durable mailbox is stored with the execution record, so it shares PostgreSQL
ownership, transaction and recovery guarantees. Transitions are queued → claimed
→ started → reported. Claim and start replies are retained. Heartbeats use increasing
sequence numbers, retain the last reply and never extend a lease on duplicate
replay. Completion retains the exact result and receipt; conflicting results fail.
Every command repeats native authorization, including receipt replay. Claim,
start and renewal also repeat the original application's execute/retry/repair grants. No caller
can supply its own scope, worker ID, engine generation or operation identity.

Leases use the coordinator clock, with a fixed 30-second duration capped by the
original operation deadline. Expiry stops admission and live completion; it does
not prove cleanup, release unknown budget, or authorize another worker. A late
completion may retain evidence for explicit reconciliation, but cannot advance
work. Workers must stop beginning effects when renewal fails. This is an execution
lease, not W6's transactional resource fence.

## Crash windows

| Window | Result |
| --- | --- |
| Claim reply lost | Same claim and actor return the original claim; another claim conflicts |
| Start reply lost | Replay same start; never infer a start from a heartbeat or timeout |
| Completion reply lost | Identical completion returns the durable receipt without re-execution |
| Heartbeat reply lost | Same sequence returns original expiry; old sequence fails |
| Worker lost / lease expired | Attempt becomes uncertain; no automatic reassignment |
| Cancellation requested | Claim/start stop; heartbeat asks worker to stop; only a reported result proves its outcome |
| Server restart | Existing conservative workflow recovery suspends work; mailbox and evidence survive; explicit inspect/resume required |
| Result after restart/expiry | Retain evidence only; no implicit graph continuation |
| Changed worker, claim, output or operation identity | Reject without altering the accepted evidence |

This profile deliberately preserves the engine's explicit restart reconciliation.
Automatic reattachment and continuation need a separate recovery-contract change.
The live engine continuously waits for worker completion and advances dependencies
without application scheduling. Pending work is discovered per known workflow,
bounded by the existing graph limits. It occupies a local admission slot while
waiting. Global worker routing/registration, pool fairness, lease sweep indexes,
automatic reattachment, worker process supervision and resource fencing remain
later S2/W4/W6 work. The independent worker SDK handles wire calls; the worker host
owns execution, durable effect receipts and replaying uncertain HTTP replies.

## Packaged host

`Loom.Server.Host` supervises the PostgreSQL pool, named instance and HTTP listener.
Loss of the pool or instance shuts down the whole host, including HTTP; no child
silently reacquires ownership. Migration is an explicit deployment step, never
runtime startup. The host requires a trusted operation/workflow registry, native
policy and credential resolver. Credentials stay in host configuration. Restart is
an operator action, with the same durable instance ID and compatible registrations.
