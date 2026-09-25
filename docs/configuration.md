# Configuration

Loom is configured by its host application. There is no root `config/sys.config`,
standalone node cookie, or global `planner.project_options` configuration in the
current product. Separate engine options, trusted worker configuration and host
runtime environment from user-supplied workflow input.

## Durable storage

Storage is explicit on every instance:

```elixir
{Loom,
 id: "documents", name: MyApp.Loom,
 storage: {:postgres, pool},
 operations: operations,
 authorization: %{module: MyApp.Policy, options: %{}}}
```

PostgreSQL is the only durable backend. `storage: :ets` is an explicit ephemeral
option for tests and demos. Missing storage and Mnesia selection are rejected.
The dashboard example defaults to PostgreSQL; the generic SDK does not choose a
backend or start a database automatically.

Current core schema is **9**. Administrative setup is explicit:

```elixir
{:ok, _} = Application.ensure_all_started(:loom_elixir)
{:ok, %{schema_version: 9}} = Loom.Postgres.migrate(migration_config)
:ok = Loom.Postgres.grant_runtime(migration_config, "loom_runtime")
{:ok, pool} = Loom.Postgres.start_pool(:my_app_loom_pool, runtime_config)
```

`migration_config` uses the role that owns schema changes. `runtime_config` uses a
separate role with granted runtime access. The database/roles must already exist.
The engine migration does not create host business tables: apply those through your
host's migration process. Runtime startup checks schema version, checksums and
structure; it never silently migrates or falls back to ETS.

## PostgreSQL connection map

```elixir
runtime_config = %{
  host: "db.internal",
  port: 5432,
  database: "my_product",
  username: "loom_runtime",
  password: fn -> MyApp.Secrets.database_password() end,
  tls: :verify,
  pool_size: 4
}
```

`MyApp.Secrets` represents your host's secret provider, not a Loom module.
Required keys are `host`, `database`, `username` and `password`. A password can be a
nonempty binary or a zero-argument callback. Use callbacks to avoid placing raw
credentials in long-lived configuration dumps; they are not secret storage by
themselves. Never log the connection map.

Verified TLS is the default, with system trust roots or an optional `cacertfile`.
Explicit `tls: :local` permits plaintext only for literal `127.0.0.1` or `::1`
fixtures. `localhost` is not accepted for that exception. Unknown map keys are rejected.

| Setting | Default | Maximum |
| --- | ---: | ---: |
| `port` | 5432 | 65535 |
| `connect_timeout_ms` | 5000 | 30000 |
| `statement_timeout_ms` | 5000 | 60000 |
| `lock_timeout_ms` | 2000 | 60000 |
| `checkout_timeout_ms` | 1000 | 30000 |
| `transaction_timeout_ms` | 15000 | 120000 |
| `pool_size` | 4 | 64 |
| `queue_max` | 32 | 256 |

Values must be positive integers; lock timeout cannot exceed statement timeout.
Pool names must come from finite trusted atoms, never tenant IDs converted into
atoms. Use direct sessions to a writable PostgreSQL 18 primary. The checked fixture
pins 18.6 with durable server settings; replicas and transaction-mode connection
proxies are outside the supported profile. See the [database reference](../examples/postgres/README.md).

The host owns pool lifetime and monitors failure. Keep PostgreSQL instance children
temporary, stop instances before stopping their pool, and explicitly restart after
ownership loss. Follow the [embedded storage owner](../examples/embedded_host/lib/embedded_host/storage.ex).

## Instance options

The [SDK reference](../packages/loom_elixir/README.md) documents complete shapes and
command contracts. Common options are:

| Option | Meaning |
| --- | --- |
| `id` | Stable binary persistent namespace. Changing it selects different state. |
| `name` | Optional OTP name for local API calls. |
| `storage` | `{:postgres, pool}` or explicit ephemeral `:ets`. |
| `operations` | Map from `{operation_name, version}` to trusted module, options and effect class. |
| `authorization` | Host policy module/options; missing or failed authorization denies. |
| `capacity` | Local worker and outstanding-operation admission configuration. |
| `budget_microunits` | Enable durable verified-budget admission; this is not token pricing. |
| `event_history_limit` | Optional event window pinned for new workflows. |
| `activity` | Host redactor and bounded activity configuration. |
| `telemetry` | Enable bounded local API telemetry; reads need separate authority. |

Keep operation versions and receipt verification compatible with retained attempts.
Startup capacity defaults do not overwrite already persisted operator changes.
A new setting does not reset attempts, recover unknown effects or replenish budgets.

## Dashboard example environment

These variables belong to `examples/dashboard_host`, not the generic SDK:

| Variable | Purpose |
| --- | --- |
| `LOOM_STORAGE` | Must be `postgres`; that is also the default. |
| `LOOM_PG_HOST`, `LOOM_PG_DATABASE`, `LOOM_PG_USERNAME` | Required database identity. |
| `LOOM_PG_PORT` | Database port, default 5432. |
| `LOOM_PG_TLS` | `verify` by default; `local` for literal loopback fixtures. |
| `LOOM_PG_PASSWORD_FILE` | Private runtime password file; an invalid configured file does not fall back. |
| `LOOM_PG_PASSWORD` | Supported only when no password file is configured. |
| `LOOM_RECEIPT_KEY_FILE` | Private, stable 64-character lowercase hex receipt key. |
| `PHX_SERVER` | `true` or `1` starts the HTTP server. |
| `PORT` | HTTP port; raw host default 4105, preview launcher default 4116. |
| `LOOM_DEMO_SEED` | `false` by default; explicit `true` adds demo fixtures. |
| `LOOM_BUDGET_MICROUNITS` | Optional demo budget. |
| `LOOM_EVENT_HISTORY_LIMIT` | Optional event window for new runs. |

The preview launcher supplies file-backed secrets, loopback database settings and
`LOOM_DEMO_SEED=false`. It deliberately strips inherited `LOOM_*` environment before
building that configuration. Setting an extra variable in the launching shell does
not override the launcher's managed values. For a customized host, use explicit
host runtime configuration and its documented environment.

## Dashboard collection limits

Trusted host configuration can set `:loom_dashboard, :collection_options`.
Defaults are 20 rows/page and scan limits of 10,000 workflows, attempts and steps.
Page size accepts 1–100, scan limits up to 200,000. Browser URLs cannot raise them.
A larger bound is a resource allowance, not a measured capacity promise. PostgreSQL
reads retain transfer, memory and deadline bounds and return errors rather than
partial totals. Start with defaults; narrow time ranges before increasing limits.

## Loom Code configuration

Configure repository aliases, absolute repository/workspace paths, base refs,
1–4 validation executable/argument pairs, an agent module/options, a stable secret
receipt key of at least 32 bytes and a process timeout. See
[Loom Code workflows](coding-workflows.md) and its [package reference](../packages/loom_code/README.md).
Repository paths, executable names, environment and agent permissions belong to
trusted host configuration, not objectives or workflow inputs.

### Local command output and cleanup

Loom Code defaults to a 300,000 ms per-command timeout and a 64 KiB output cap.
Its Linux process guard cleans up descendants; it is not a sandbox for untrusted
repository code. A timeout/output-limit error can follow external side effects.
Inspect the original attempt instead of automatically starting another command.

### Automatic repair and replanning

Current Loom Code uses a fixed graph with 1–5 explicit code/validate/review rounds
(default 2), native progress guards and a mandatory publication gate. It does not
implement the former standalone `repair_planner` or dynamic task-graph replanning.

### Objective acceptance

Current completion means that the configured fixed workflow, checks, review and
gate succeeded. The old standalone independent objective-acceptance/intake service
is not shipped. Hosts can implement additional acceptance as registered operations
and gates within the supported workflow contract.
