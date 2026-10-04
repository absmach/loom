# PostgreSQL service release and independent worker fixture

This deployable example uses `Loom.Server.Host` to supervise its runtime pool,
coordinator and HTTP listener. Pool/ownership loss shuts down the host. Migration
is explicit, through `Loom.Postgres.migrate/1` and `grant_runtime/2`, before startup;
runtime startup never changes the schema or reacquires a lost owner automatically.

The packaged supervisor is reusable with your trusted operations, workflows,
credential resolver and native policy. This example's `ServiceHost.Fixture` grants
only deterministic fixture actions. Replace it for a real application; it does not
implement Atomic permissions, Airlock or production effect verification.

## Build and run

From this directory, fetch dependencies and build the OTP release:

```sh
mix deps.get
MIX_ENV=prod mix release
```

Configure `LOOM_INSTANCE_ID` (stable across restarts), `LOOM_HTTP_PORT`,
`LOOM_PG_HOST`, `LOOM_PG_PORT`, `LOOM_PG_DATABASE`, `LOOM_PG_USERNAME`, and
`LOOM_PG_PASSWORD`. `LOOM_PG_TLS` defaults to `verify`; `local` is accepted only
for loopback fixtures. Set distinct `LOOM_APP_TOKEN` and `LOOM_WORKER_TOKEN`
secrets of at least 24 bytes. Supply secrets through your deployment environment,
not versioned files or command-line arguments.

```sh
_build/prod/rel/service_host/bin/service_host start
```

HTTP binds to loopback. The two registered workflows are `fixture-code` and
`fixture-text`, version `1`; input is `{"mode":"code"}` or `{"mode":"text"}`.
Each contains two dependent remote operations. Definitions, policy and operation
registrations remain trusted deployment configuration.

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

The runner owns a unique PostgreSQL Compose project, prepares a new database,
runs server tests, builds this release, and launches three cold server VMs plus
six independent worker VMs. It kills the coordinator twice, verifies submission
and event replay, recovers recorded worker evidence, explicitly reconciles/resumes,
and completes both workflows with four unique fixture effects. Logs and JSON
reports are retained in the chosen directory; the database is cleaned afterward.

This qualifies S1f packaging and the first S2a worker protocol, not HA, automatic
restart continuation, a global worker fleet, resource fencing or Atomic cutover.
The first worker profile uses known workflow IDs and existing local capacity while
waiting. Follow the [worker design](../../docs/internal/design/remote-worker-lifecycle.md)
for the remaining recovery, routing and capacity work.
