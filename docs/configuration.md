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

Current core schema is **21**. Administrative setup is explicit:

```elixir
{:ok, _} = Application.ensure_all_started(:loom_elixir)
{:ok, %{schema_version: 21}} = Loom.Postgres.migrate(migration_config)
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

`queue_max` and `checkout_timeout_ms` shed load from public calls: when every
connection is busy and the queue is full, or a connection does not come free in
time, the call returns `unavailable` at once and the caller retries it with the
same command id. The engine's own work (a run's steps and coordinator, timers,
flow releases, recovery) is never shed: it waits its turn, with backoff, for as
long as `transaction_timeout_ms` allows. An overloaded pool therefore slows an
instance down without stopping it; only a store unreachable for longer than that
fails the work that was waiting.

An instance's writes commit one at a time. A writer waits for its turn inside
the VM before it borrows a connection, so writers never fill the pool while
they wait: the other connections stay free for reads. A public write waits for
its turn up to `lock_timeout_ms`, then returns `unavailable`; the engine's own
writes wait up to `transaction_timeout_ms`.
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
| `budget_microunits` | Enable durable verified-budget admission; this is not token pricing. |
| `event_history_limit` | Optional event window pinned for new workflows. |
| `capacity` | `max_workers` (local steps at once, default 4), `max_outstanding` (default unlimited) and `when_full`: `:refuse` (default) denies a step beyond a limit of outstanding operations, `:wait` queues it. See [outstanding operation capacity](../packages/loom_elixir/README.md#outstanding-operation-capacity). |
| `activity` | Host redactor and bounded activity configuration. |
| `telemetry` | Enable bounded local API telemetry; reads need separate authority. |
| `notification` | Durable workflow notifications: `types`, host `adapter` (a `Loom.Notifier`), `adapter_options`, and optional `max_attempts`, `retry_delay_ms`, `timeout_ms`, `poll_ms`. Nothing is recorded unless `types` is set. |
| `services` | Workflows exposed to other teams' runs by name: `scope` (`application`, `resource`, `tenant` as a string or `:caller`), `actor` and `definition`. See [service calls](execution-primitives.md#service-calls-across-teams). |
| `rate_limits` | Shared rate limiters by name: `limit`, `period_ms`, optional `partition` (`:instance` or `:tenant`) and `max_keys`. Steps and journaled code draw from them; operator changes (`Loom.set_rate_limit/3`) replace them once stored. See [shared rate limits](execution-primitives.md#shared-rate-limits). |
| `circuit_breakers` | Circuit breakers by name: optional `failure_threshold`, `window_ms`, `open_ms`, `max_open_ms`, `probes`, `probe_timeout_ms` and `when_open` (`:wait` or `:fail`). Steps and journaled calls that name one wait (or fail) while it is open; operators force it open or closed with `Loom.set_circuit_breaker/3`. See [circuit breakers](execution-primitives.md#circuit-breakers). |
| `fault_injection` | `true` lets tests inject faults (`Loom.Testing.inject_fault/2`): crashes at journaled calls, lost outcomes, expired leases and worker partitions. Default `false`; never enable it in production. See [testing failure handling](testing-failures.md). |
| `restart_recovery` | What a restart does with runs that were active: `:automatic` (default) resumes a run when each in-flight attempt can be watched again (a remote attempt) or replaced safely (a journaled step whose open calls are all safe to repeat), and suspends it otherwise; `:explicit` suspends every active run for an operator. Pinned on each run at submission. See [restarts](execution-primitives.md#restarts). |
| `remote` | Remote dispatch: `max_outstanding`, `lease_ms` (3 s to 10 min, default 30 s), `cancel_grace_ms`, and `recovery: :reattach` to resume runs whose remote attempts are all still live without any replacement (required by [high availability](high-availability.md)). When a lease lapses, an attempt its worker started is a lost worker; one it only claimed is offered again, as the same attempt, since a worker may not execute before `start` succeeds (a completion without it is refused with `attempt_not_started`). An operation's own `lease_ms` overrides the default. |

Keep operation versions and receipt verification compatible with retained attempts.
Startup values for `budget_microunits`, `capacity.max_workers` and
`capacity.max_outstanding` seed a new instance once. After that the stored setting
wins, even if no operator ever changed it: change it with `set_budget`,
`set_capacity` or `set_outstanding_capacity` (a warning is logged at startup when
the configuration no longer matches).
A new setting does not reset attempts, recover unknown effects or replenish budgets.

## Dashboard example environment

The [example host runtime reference](../examples/dashboard_host/README.md#runtime-configuration)
owns its database, secret-file, port, application/environment label, budget and
fixture variables. These configure `examples/dashboard_host`, not the generic SDK.
The [durable server](durable-server.md#settings), which the [Compose stack](getting-started.md)
runs, has its own.

The native preview launcher supplies file-backed secrets, loopback database settings
and `LOOM_DEMO_SEED=false`. It deliberately strips inherited `LOOM_*` variables;
extra shell variables do not override its managed values. A separately provisioned
host receives the documented runtime environment directly.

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

Process limits, provider profiles, repair rounds and publication behavior are
covered in [Coding workflows](coding-workflows.md#process-behavior). The shared
service/worker host has its own [configuration reference](../examples/service_host/README.md).
