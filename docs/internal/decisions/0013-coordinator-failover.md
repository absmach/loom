# ADR 0013: PostgreSQL-arbitrated coordinator failover

**Status:** Accepted; implemented with bounded qualification


> Status update, 8 October 2026: Opt-in coordinator HA is implemented and qualified on two processes sharing one machine and one PostgreSQL primary. Separate-host/database-promotion qualification remains open. See [High availability](../../high-availability.md).
> The original decision context and acceptance criteria below are retained as history.

## Topology and authority

Two independent service processes run the same immutable workflow/operation registry,
authorization policy, credentials and instance ID against one authoritative writable
PostgreSQL 18 primary. They do not require distributed Erlang. A load balancer routes
only to `/health/ready` successes. The standby owns no engine instance or HTTP listener.
`Loom.Server.HA` is opt-in; existing embedded and fail-stop host behavior stays supported.

PostgreSQL's existing dedicated session advisory lock is the election authority.
Acquisition advances the durable owner epoch while locking the instance row. Every
store transaction verifies the current epoch, backend PID and ownership lock before
and after its body. Candidate probes are advisory only: actual startup must acquire
the native lock. A candidate never terminates a competing database session.

An HA wrapper supervises bounded asynchronous startup attempts and retries with
jitter. Ownership loss still shuts down the entire active host/listener. Only after
that runtime ends can its wrapper try again; each successful acquisition has a new
epoch and performs normal conservative recovery. HTTP starts after recovery has
finished. Recovered remote attempts keep their original claim and effect/accounting
identities. An uncertain or expired operation is not automatically reassigned.
The supported HA execution profile uses independent durable remote workers with
`remote.recovery: :reattach`; receiver-side fences remain necessary for mutation.

## Partitions and clocks

Election uses database session ownership, not wall-clock leases or clock agreement
between candidates. Local monotonic timers bound probe/startup timeouts and retries.
A broken owner connection causes fail-stop. A stale process whose database session
has disappeared is fenced even before it notices the loss. A black-holed connection
can retain its database lock until PostgreSQL observes disconnect; the standby waits.
Availability never overrides that lock. TCP keepalive/dead-peer detection belongs to
the deployment; a permanently isolated live database backend has no finite takeover
promise without detection. A process-to-process partition has no election effect.

The database must never expose two writable primaries. This profile does not manage
PostgreSQL replication, promotion, stale replicas or infrastructure fencing. Database
outage tests require both coordinators to become unavailable and recover when the
same primary returns. Database failover requires separately qualified synchronous,
lossless promotion and fencing of the old primary; it is not proved by this profile.

## Deployment and upgrade

Candidates need separate VM/process names, pool names within a VM, and listener
addresses, but identical persistent instance identity and immutable execution
configuration. The HA wrapper rejects local operation dispatch and unnamed instances.
A drained service remains unready after takeover; election cannot reopen admission.
A live host never gets preempted just because a preferred candidate returns.

For a schema upgrade, drain and stop every candidate before the explicit migration.
Upgrade both candidate binaries/configuration before enabling them again. Stop all
candidates before restore, and follow the independent recovery-authority procedure;
HA must not race an administrative restore or bypass restore guards. Rollback follows
the existing matching-binary/schema/backup procedure. Automatic rolling incompatible
upgrades and multi-region active-active operation are outside this topology.

## Qualification contract (declared before measurement)

Use two fresh BEAM processes, independent HTTP listeners and database TCP proxies,
a disposable PostgreSQL 18 container with 32 connections (8 per candidate pool
plus owners, probes and administration), and independent remote worker requests.
Connection capacity must include the old pool while its partition times out.
Exercise simultaneous startup, active-process death, one candidate's database
partition, a black-holed path, a frozen stale owner, repeated failovers, database
outage/recovery and standby restart. Verify exact command replay, no new claim for
in-flight work, unique effect/usage receipts, monotonically increasing owner epochs,
and rejection of stale writes. Target takeover within 15 seconds after the database
releases the prior owner's session; safety must hold before release too.

Scale acceptance: two application scopes, 8 concurrent clients, at least 10,240
historical usage rows, at least 1,024 completed remote workflows and a 10-minute
sustained run. Record per-application completion counts, every request latency,
aggregate p95 below 2,000 ms, throughput at least 2 workflows/second, and retained
BEAM memory growth below 256 MiB after collection. Preserve effect/charge identity,
zero held attempts after settlement and no cross-scope reads. Sample memory and
progress each minute; no minute may show starvation of either application. Publish
hardware, database settings, exact source fingerprint, elapsed duration, counts,
recovery timings, failures and cleanup. These are a bounded operating profile,
not a claim of arbitrary scale or a multi-day soak.
