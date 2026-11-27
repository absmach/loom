# Coordinator high availability

`Loom.Server.HA` runs an active/standby candidate around the existing PostgreSQL
service host. Run two independent service processes with the same persistent
instance ID, immutable workflow/operation versions and authorization configuration.
Each uses its own listener address. A load balancer sends traffic only to an endpoint
whose `/health/ready` probe returns 200.

```elixir
{Loom.Server.HA,
 pool_name: :loom_service_pool,
 postgres: postgres_config,
 ha: [retry_ms: 1000, startup_timeout_ms: 30_000],
 instance: [
   id: "shared-service",
   name: MyApp.Loom,
   authorization: %{module: MyApp.Policy, options: %{}},
   operations: MyApp.Registry.remote_operations(),
   remote: %{recovery: :reattach, max_outstanding: 64}
 ],
 server: [
   http: [port: 4100],
   workflows: MyApp.Registry.workflows(),
   authenticate: &MyApp.Credentials.resolve/1
 ]}
```

An active candidate owns the database lock and runs native recovery before opening
HTTP. A standby opens no listener or engine instance. Connection refusal from a
standby is expected; do not use liveness or a TCP-connect probe as the routing gate.
A candidate returning after failure does not preempt the current owner.
`Loom.Server.HA.status(pid)` reports local candidacy state and sanitized failure
classes; it is diagnostic, while `/health/ready` remains the routing authority.

The packaged `examples/service_host` opts in with `LOOM_HA=true` and
`LOOM_REMOTE_RECOVERY=reattach`. Deploy the same release on both nodes and configure
separate `LOOM_HTTP_PORT` addresses. Without HA, a restarted instance resumes active
runs by [automatic restart recovery](execution-primitives.md#restarts).
The local dashboard Compose deployment is unchanged; it is not made redundant by
setting an environment variable on one container.

## Ownership and effects

The existing PostgreSQL session advisory lock arbitrates one coordinator per
instance. Each successful acquisition increments the persisted owner epoch.
Transactions check the epoch, owner backend and lock before and after their body;
a stale process cannot regain write authority just by reconnecting. The candidacy
probe never grants authority or terminates a competing session.

Ownership loss shuts down the active instance and listener. The HA wrapper then
retries bounded startup attempts with jitter. Startup failures run asynchronously,
so a slow database does not block local candidacy inspection. No wall-clock lease
or synchronized clocks are needed for election.

Use independent durable remote workers. HA rejects local operation dispatch and
requires `remote.recovery: :reattach`. Work that remains eligible reconnects under
its original attempt/claim identity, budget and usage receipts. Expired or uncertain
work follows existing explicit recovery; failover does not authorize repeating an
external effect. Mutation receivers must still enforce the existing effect identity
and resource-fence contracts.

Clients reconnect after transport failure and replay the exact retained command ID
and body when resolving a lost acknowledgement. A new command ID is new work.
Workers retain their original claim and receipt journal. Admission drain is durable:
a new owner cannot turn a drained service into a ready endpoint.

## Database and network requirements

This profile has one authoritative writable PostgreSQL 18 primary. Both coordinators
need runtime credentials and verified TLS outside loopback qualification. They need
no direct connection to each other or distributed Erlang. Reserve enough database
connections for the active pool, dedicated owner, standby probe and administration.
Do not share a candidate's pool with unrelated local hosts.

A black-holed owner connection can retain its server-side lock until disconnect is
detected. The standby waits; it never steals a lock on a timer. Configure and monitor
PostgreSQL/network dead-peer detection for the deployment's recovery objective.
[PostgreSQL advisory-lock behavior](https://www.postgresql.org/docs/18/explicit-locking.html#ADVISORY-LOCKS)
and [connection settings](https://www.postgresql.org/docs/18/runtime-config-connection.html)
define that infrastructure boundary. Takeover timing starts after the old database
session is released, not at an undetectable physical partition.

Both coordinators become unavailable when the authoritative database is unavailable.
The wrapper does not manage replication or database promotion. A separately managed
HA database must guarantee lossless promotion and fence the previous primary; two
writable primaries violate this contract. Local process/proxy evidence does not
qualify a cloud load balancer, multi-host failure domains or PostgreSQL failover.

## Upgrade and recovery

Drain, settle work as appropriate, stop **all** candidates, back up and explicitly
migrate before a schema upgrade. Install compatible binaries, immutable registries,
authority configuration and credentials on both candidates before starting them.
Use a health-routed endpoint for clients and remote workers. Do not perform an
incompatible rolling upgrade through automatic candidacy.

Stop all candidates before restoring the engine database. Restore/reconcile against
the independent recovery authority as documented in [service operations](service-operations.md).
Only restart candidates after the recovery gate permits execution. Election cannot
repair lost acknowledged data or reset resource fences. Rollback requires the
matching schema/binary/backup and effect reconciliation.

## Qualified operating profile

The two-process local profile passed 2,273 remote workflows over 601 seconds with
8 concurrent clients, two application scopes and 10,240 imported accounting rows.
It measured 3.78 workflows/second, 164 ms request p95 and 94 MiB retained BEAM memory
growth after collection. Recovery after that load took 1.21 seconds. These are
observations for this bounded workload, not capacity guarantees for other deployments.

[ADR 0013](internal/decisions/0013-coordinator-failover.md) records the accepted design
and predeclared thresholds. The [batch record](archive/design/ha-scale-batch3.md)
publishes hardware, all failure drills, evidence and limits. Separate machines,
production routing, database promotion and multi-day load need target-environment
qualification.
