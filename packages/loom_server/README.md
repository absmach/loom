# Loom Server: application, administration and worker APIs

`loom_server` exposes the public Loom SDK through authenticated HTTP/JSON and
bounded SSE replay. The v0.1.0 platform includes the packaged host, worker fleet
protocol, scoped discovery, restart reattachment, runtime admission, lifecycle
controls and opt-in coordinator HA. Target-provider acceptance and application
production migrations remain separate integration work.

## Host configuration

Add `{:loom_server, path: "../loom/packages/loom_server"}` to an Elixir host.
Start a Loom instance with a stable namespace, PostgreSQL storage, registered
operations and explicit native authorization using the [embedding guide](../../docs/embedding.md).
Then supervise the listener:

```elixir
{Loom.Server,
 instance: MyHost.Loom,
 workflows: %{{"generate", "1"} => MyHost.Workflows.generate_v1()},
 authenticate: &MyHost.Credentials.resolve/1,
 http: [ip: {127, 0, 0, 1}, port: 4100]}
```

`resolve/1` receives a bearer token and returns a current trusted principal:

```elixir
{:ok, %{
  context: %{
    schema_version: 1,
    scope: %{application: "atomic", tenant: "trusted-account", resource: "runs"},
    actor: %{id: "atomic-service", authority_ref: "current-grant"}
  },
  workflows: [{"generate", "1"}],
  roles: [:application]
}}
```

Return `:error` for unknown, expired or revoked credentials. Authentication runs
on every request/reconnect; native authorization also runs on every command/query,
including replay. Account/resource identities come from the resolver, never from
input fields. The initial API supports one exact trusted scope per credential;
caller-selected account delegation is not implemented. Provision scoped credentials
or resolve account authority through a trusted host integration.

Optional trusted `roles` defaults to `[:application]`. Grant `:operator` explicitly
for shared capacity/telemetry, `:accounting` for budget/corrections, and `:reporter`
for retained attempt reports. Combine roles only where intended. These route checks
are additional to native action policy; they do not verify effect receipts or grant
worker authority. Reject/expire a credential in the resolver and revoke its retained
`authority_ref` in native policy for background schedules as well as HTTP requests.

Workflow definitions are immutable deployment configuration. Registry keys must
match the definition name/version; retain old versions for command replay.
Executable definitions cannot be uploaded through the API. The listener starts no
storage, performs no migrations and never overrides native authorization.

Loopback is the default. Configure Bandit TLS or private TLS ingress for network
use. Tokens must not appear in URLs or access logs. Configure the available
[runtime admission controls](../../docs/runtime-admission.md) for the workload;
a production credential issuer remains host-owned.

## Version 1 routes

The [API reference](API.md) defines read options, pagination, validation errors and
compatibility conventions. The server/client now cover all 52 existing facade methods,
plus capability discovery. Two facade methods are client subscription consumers over
existing read routes. Eleven worker command methods, one fleet inventory method and four lease methods extend that surface. The
[OpenAPI document](priv/openapi.json) inventories all 105 HTTP operations; its projection responses remain extensible. See its route and command
tables for these families; the original core routes are listed below.

Every request requires `Authorization: Bearer <credential>`. POST bodies require
`Content-Type: application/json`, are limited to 128 KiB, and reject missing or
unknown top-level fields. Input stays JSON; network fields never create atoms.
Successful responses use HTTP 200, including replay.

| Route | Request |
| --- | --- |
| `POST /v1/runs` | `command_id`, `workflow`, `version`, `host_run_id`, `input`; optional `session` |
| `GET /v1/runs` | Filtered/paged readable runs and optional execution/usage summaries |
| `GET /v1/runs/:id/attempts` | Paged attempt and optional wait history |
| `GET /v1/runs/:id/steps/:step/attempts/:attempt` | Exact attempt evidence |
| `GET /v1/runs/:id/steps/:step/attempts/:attempt/activity` | Retained redacted activity |
| `GET /v1/runs/:id/steps/:step/attempts/:attempt/spans` | Explicit model/tool spans |
| `GET /v1/runs/:id/steps/:step/attempts/:attempt/child-runs` | Authorized declared child relationships |
| `GET /v1/runs/:id` | Authorized snapshot |
| `GET /v1/runs/:id/events` | Optional `after_sequence` (default 0), `limit` (1–100, default 100), `types` (JSON array) |
| `POST /v1/runs/:id/cancel` | `command_id`, `expected_revision`, `reason` |
| `POST /v1/runs/:id/gate-decisions` | `command_id`, `expected_revision`, `gate_id`, `candidate_digest`, `evidence_digest`, `policy_version`, `decision`, `receipt_ref` |

Use a stable `command_id` for submission redelivery. Identical payloads return the
same `workflow_id`; changed payloads return 409. The engine namespace is **instance
plus exact trusted application/tenant/resource scope**. Reuse across scopes creates
different runs. Keep the original scope on retries; an application-wide key directory
spanning scopes is not implemented. Credentials may rotate without changing scope.
`host_run_id` is product correlation, not the idempotency key.

Cancellation revokes further starts. For a remote attempt without a start
acknowledgement, the engine records a durable no-start receipt and settles its
reservation at zero. Started external execution requires cleanup evidence;
cancellation intent alone cannot prove it stopped. After reconciliation settles
every attempt and runtime binding, a suspended run whose `admission_hold.cancellable`
is true accepts explicit cancellation, including after service restart. Outstanding
provider-call reservations still require their own usage receipts. Gate decisions
are `"approve"` or `"reject"`. Copy the revision and gate evidence fields from the
reviewed snapshot; the server never substitutes a newer revision to make stale
commands succeed. Native product policy must validate approval receipts.

JSON events return `events`, `next_cursor`, `has_more` and `event_history`. With
`Accept: text/event-stream`, SSE frames use the durable workflow sequence as `id`.
Each connection serves one bounded page, ends with a `loom_page` metadata frame,
and closes. Reconnect with `Last-Event-ID`,
which takes precedence over the URL cursor. This is replay/polling, not a permanent
push connection. Native browser EventSource cannot supply bearer headers; use an
authenticated streaming client. `loom_client` now provides acknowledged SSE
consumers, explicit cancellation, transient read reconnects and cursor recovery errors.
Activity reads support one `loom_activity_page` SSE frame with full capture metadata.

Errors use `{"schema_version":1,"error":{"code":"..."}}`: 401 authentication,
403 forbidden, 404 unavailable/cross-scope run, 409 idempotency/revision conflicts,
413 oversized body, 415 media type, 422 invalid command, 503 instance unavailable.
Expired/ahead cursors return 409 with `oldest_cursor` and `latest_cursor`. Read a new
snapshot and explicitly recover from its revision; never silently skip expired
events. Native protocol nulls become JSON `null`.

## Validation and limits

```sh
cd packages/loom_server
mix deps.get
mix test
```

Tests use two application identities over loopback HTTP and real deterministic
engine operations. They cover concurrent submission/replay, changed payloads, scope
injection, revoked authority, gate/cancel receipts, cursor expiry and SSE reconnect.
Discovery/recovery/bulk/schedule tests also cover session authority, verified retry,
resume, external cancellation, delayed retry cancellation, mixed bulk outcomes,
actor-bound receipts, immutable templates and revocation before recurring dispatch.
The remaining surface tests cover explicit service roles, shared setting replay,
late attempt reports versus verified accounting, child lineage, telemetry, SSE
backpressure, malformed/oversized/truncated pages, cancellation and bounded retries.
The default suite uses disposable ETS. To run the same HTTP suite plus an instance
restart checks on an owned disposable PostgreSQL database:

```sh
# From the repository root; requires Docker and fetched package dependencies.
python3 scripts/check_postgres_server.py --output /tmp/loom-server-api-check
```

The runner creates a unique Compose project, migrates only its new test database,
records source/revision evidence and removes the project afterward. This checks
application API persistence, including retained evidence, schedule occurrences and
bulk receipts. It also builds the packaged service release and qualifies worker
recovery across separate server/client VMs; it does not qualify database failover. Applications can
use [loom_client](../loom_client/README.md) without linking the engine.

Workers have scoped discovery across workflows, independent bounded remote admission,
a supervised client runtime and observed cancellation cleanup. Compatible remote-only
workflows can opt into reattachment of their original attempts after restart. See the
[worker contract](API.md#discoverable-workers-and-reattachment-s2b). Dynamic worker
presence, trace propagation, bounded composition, stable-call accounting and resource
fencing are implemented. S4 adds named-pool fairness and the Airlock integration;
production cutover still needs the later storage/recovery, operating-envelope and
product integration gates. Deploy schema 15 explicitly before starting this version.

## Packaged durable host

Use `Loom.Server.Host` when the service should own its runtime pool and instance:

```elixir
{Loom.Server.Host,
 pool_name: :my_loom_pool,
 postgres: runtime_database_config,
 instance: [id: "stable-instance", name: MyHost.Loom,
   authorization: %{module: MyHost.Policy, options: %{}},
   operations: MyHost.Operations.registry()],
 server: [workflows: MyHost.Workflows.registry(),
   authenticate: &MyHost.Credentials.resolve/1,
   http: [port: 4100]]}
```

Migrate separately with administrative credentials. The host stops its listener
when the pool or instance dies and has a temporary child specification; deliberate
host restart is required. See the [release example](../../examples/service_host/README.md).

For automatic coordinator failover, use `Loom.Server.HA` with remote-only operations
and reattachment. The [HA guide](../../docs/high-availability.md) specifies the
active/standby topology, readiness routing and measured qualification limits.

Remote operation entries add `dispatch: :remote`. A worker principal has exactly
`roles: [:worker]` and a stable actor ID. That credential can only use capability
and worker routes; application credentials cannot use worker routes. Use
`Loom.Workers` in process or `Loom.Client.Worker` independently, with the
[worker protocol](API.md#remote-worker-protocol-s2a). Live completions advance the
graph. Expiry preserves uncertainty. Restart defaults to explicit reconciliation;
`remote.recovery: :reattach` enables the eligible remote-only profile.

See [execution primitives](../../docs/execution-primitives.md) for bounded loops, named signals, native child
workflows, stable-call accounting, resource fencing, worker inventory and tracing.

S4 adds named remote pools, durable runtime bindings, the Airlock worker/gateway
adapter and schedule overlap prevention. See [runtime admission](../../docs/runtime-admission.md)
for schema 12, public APIs, configuration and supported qualification limits.

S5 adds schema 13 and 18 lifecycle methods for verified archives, account quotas,
historical accounting imports and controlled restore. See [storage lifecycle](../../docs/storage-lifecycle.md)
for client examples, host configuration and the settled-checkpoint restore boundary.

S6 adds durable drain/readiness, file-backed credential rotation, active-checkpoint
settlement, permanent namespace retirement and resumable archive GC. See the
[service operations runbook](../../docs/service-operations.md) for deployment,
upgrade, recovery, operator controls and the bounded single-owner profile.
