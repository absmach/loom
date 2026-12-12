# PostgreSQL service release and independent worker fixture

This deployable example uses `Loom.Server.Host` to supervise its runtime pool,
coordinator and HTTP listener. Pool/ownership loss shuts down the host. Migration
is explicit, through `Loom.Postgres.migrate/1` and `grant_runtime/2`, before startup;
runtime startup never changes the schema or reacquires a lost owner automatically.

The packaged supervisor is reusable with your trusted operations, workflows,
credential resolver and native policy. This example's `ServiceHost.Fixture` grants
only deterministic fixture actions. Replace it for a real application; it does not
implement application permissions, Airlock or production effect verification.

## Build and run

From this directory, fetch dependencies and build the OTP release:

```sh
mix deps.get
MIX_ENV=prod mix release
```

Configure `LOOM_INSTANCE_ID` (stable across restarts), `LOOM_HTTP_PORT`,
`LOOM_PG_HOST`, `LOOM_PG_PORT`, `LOOM_PG_DATABASE`, `LOOM_PG_USERNAME`, and
`LOOM_PG_PASSWORD`. `LOOM_PG_TLS` defaults to `verify`; `local` is accepted only
for loopback fixtures, and `off` only for a database whose every address is private. Set distinct `LOOM_APP_TOKEN` and `LOOM_WORKER_TOKEN`
secrets of at least 24 bytes. Supply secrets through your deployment environment,
not versioned files or command-line arguments.

```sh
_build/prod/rel/service_host/bin/service_host start
```

HTTP binds to loopback. The original registered workflows are `fixture-code` and
`fixture-text`, version `1`; input is `{"mode":"code"}` or `{"mode":"text"}`.
Each contains two dependent remote operations. Definitions, policy and operation
registrations remain trusted deployment configuration.

Set `LOOM_HA=true` with `LOOM_REMOTE_RECOVERY=reattach` to enable automatic
coordinator candidacy. Run two separate service processes with the same instance
ID and registry, independent listener addresses, and health-based routing. See the
[HA guide](../../docs/high-availability.md) for database requirements, deployment
steps and the separate two-candidate qualification profile.

`worker.exs` runs from `packages/loom_client` in a different VM, with no Loom engine.
It creates deterministic code/text artifacts, records the operation identity and
completion body, then deliberately discards/replays completion replies. Its local
files are an acceptance fixture, not a general transactional effect store. It never
calls a model, executes generated code or writes to a product database.

## Reproducible qualification

From the repository root, with Docker and package dependencies available:

```sh
python3 scripts/check_postgres_server.py --output /tmp/loom-service-qualification
```

The runner owns a unique PostgreSQL Compose project, checks the retained upgrade paths and current schema, runs
server tests and builds this release. The original explicit-recovery profile uses
three cold server VMs and six independent worker VMs. It kills the coordinator,
replays submission/events and completion receipts, then reconciles/resumes.

The additional fleet profile uses two more server VMs and two supervised worker VMs.
It supplies no workflow IDs to workers, kills a coordinator during execution, checks
reattachment to the same attempt, then kills the worker after its effect is recorded
but before completion. Restart reads the durable receipt instead of re-executing.
Both coding/non-coding chains finish; a further run verifies observed cancellation
cleanup. Logs and JSON reports remain in the chosen directory; the database is removed.

`fleet_worker.exs` uses `Loom.Client.Worker.Runtime` from the independent client package.
Set `LOOM_FLEET_JOURNAL`, `LOOM_FLEET_EFFECTS`, `LOOM_FLEET_READY`, `LOOM_FIXTURE_URL`
and `LOOM_WORKER_TOKEN` as the fixture script requires. The host accepts
`LOOM_REMOTE_RECOVERY=reattach` for newly submitted remote workflows; default is
`explicit`. Linux `flock`/`cat` and a persistent journal directory are required.

This qualifies one coordinator owner and bounded workers, without HA or an
application cutover. The integrated profile below extends presence and execution semantics. See the
[S2b design](../../docs/archive/design/worker-fleet-plan.md) for supported recovery
and capacity semantics.


## Integrated execution profile

`fixture-integrated` adds a native child generate/verify loop, stable usage capture,
a durable named signal, evidence-bound approval and final publish. The runner
kills the service and worker during the second iteration, recovers the existing
receipt, then restarts again while waiting for the signal. Four actual loop calls
settle to 28 units; recovery never invokes the provider fixture again.

The complete process matrix now uses seven server and ten independent worker VMs.
It also checks that presence is cleared/reannounced and real OpenTelemetry parents
and recovery links cross the process boundary. `LOOM_TRACE_FILE` enables the
fixture's capped 256 KiB JSON-lines exporter; the release loads the optional SDK
without starting it when tracing is disabled. The worker fixture optionally loads
only the standard SDK from `LOOM_TRACE_SDK_EBIN`, while asserting engine/store code
is absent. These variables are fixture deployment controls, not client API fields.

The server suite additionally tests product-side PostgreSQL fence CAS, including a
verified child's stale publish and a released grant's activation replay. Those
product tables belong to the disposable test database, outside Loom's migrations.
See [execution primitives](../../docs/execution-primitives.md) for production host
responsibilities and [delivery evidence](../../docs/archive/design/s2c-s3-delivery.md).

The service supports durable drain/readiness, file-backed credential rotation, active-checkpoint
settlement, permanent namespace retirement and resumable archive GC. See the
[service operations runbook](../../docs/service-operations.md) for deployment,
upgrade, recovery, operator controls and the bounded single-owner profile.
