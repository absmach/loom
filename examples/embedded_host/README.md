# Embedded Loom host

A small Elixir application consuming `loom_elixir` through a normal dependency.
It supervises two named Loom instances and runs the shared draft/review/approval
fixture. One run completes; the other is cancelled. A cursor subscription receives
only the selected instance/workflow's events. No model, Git workspace or coding
runtime executes.

Tests default to ephemeral ETS:

```sh
mix deps.get
mix test
```

Development and release execution default to PostgreSQL. Set runtime credentials
for a database you have provisioned, then explicitly migrate it with a separate
migration role before starting the host:

```sh
export LOOM_PG_HOST=127.0.0.1
export LOOM_PG_PORT=5432
export LOOM_PG_DATABASE=loom_embedded
export LOOM_PG_USERNAME=loom_runtime
export LOOM_PG_PASSWORD='<runtime password>'
export LOOM_PG_TLS=local # loopback fixtures only; default is verify
export LOOM_PG_MIGRATOR_USERNAME=loom_migrator
export LOOM_PG_MIGRATOR_PASSWORD='<migration password>'

mix run --no-start -e '
  {:ok, _} = Application.ensure_all_started(:loom_elixir)
  config = Application.fetch_env!(:embedded_host, :postgres)
  admin = Map.merge(config, %{
    username: System.fetch_env!("LOOM_PG_MIGRATOR_USERNAME"),
    password: fn -> System.fetch_env!("LOOM_PG_MIGRATOR_PASSWORD") end
  })
  {:ok, %{schema_version: 8}} = Loom.Postgres.migrate(admin)
  :ok = Loom.Postgres.grant_runtime(admin, System.fetch_env!("LOOM_PG_USERNAME"))
'
mix run -e ':ok = EmbeddedHost.run()'
MIX_ENV=prod mix release
_build/prod/rel/embedded_host/bin/embedded_host eval \
  '{:ok, _} = Application.ensure_all_started(:embedded_host); :ok = EmbeddedHost.run()'
```

The host owns one finite pool for the distinct `example-a` and `example-b`
instances. Startup validates the existing schema and never performs migrations.
Missing configuration/schema fails startup. Runtime credentials cannot create
schema. Pool loss or loss of either instance's ownership stops the whole host;
recovery requires an explicit application or release restart. Stable instance IDs
preserve the two namespaces across boots. PostgreSQL mode never starts Mnesia.

`LOOM_STORAGE=postgres mix test` uses the configured, already migrated database.
`LOOM_STORAGE=ets` explicitly selects disposable development state. During the
staged transition, `LOOM_STORAGE=mnesia LOOM_MNESIA_DIR=/path/to/existing/data`
retains the legacy profile with stable node/directory identity. Selecting
PostgreSQL does not import an existing Mnesia database. Mnesia remains packaged
in load mode until its later removal phase.

The application, operations and policy live in `lib/`. `EmbeddedHost.Policy` is a
demo grant/receipt checker. Your product must provide current authorization and
real receipt verification. See the [SDK guide](../../packages/loom_elixir/README.md)
for integration contracts and execution limitations.

From the repository root:

```sh
python3 scripts/check_postgres_embedded.py --output /tmp/loom-embedded-postgres-check
python3 scripts/check_embedded_package.py # legacy compatibility
```

The PostgreSQL runner provisions disposable databases, checks missing schema and
pool/instance failure, then builds fresh path and commit-pinned Git consumers.
It removes the source snapshot before building the Git consumer's release and
checks two normal boots plus an abrupt halt and recovery at approval gates.
Both namespaces retain their original receipts without duplicate runs. See the
[qualification record](../../docs/internal/pg4-embedded-host.md). The legacy check
retains its ETS tests and two Mnesia release boots. Hex cache/network and Mix/Git
are required; the PostgreSQL runner also needs Docker Compose, OpenSSL and rebar3.
