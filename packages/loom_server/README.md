# Loom Server: application, administration and worker APIs

`loom_server` exposes the public Loom SDK through authenticated HTTP/JSON and
bounded SSE replay. The v0.4.0 platform includes the packaged host, worker fleet
protocol, scoped discovery, restart reattachment, runtime admission, lifecycle
controls and opt-in coordinator HA. Target-provider acceptance and application
production migrations remain separate integration work.

To run workflows without writing an Elixir host, use the
[durable server](../../docs/durable-server.md), which is built on this package.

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
input fields. Application, operator, accounting and reporter credentials carry one
exact trusted scope; caller-selected account delegation is not implemented. A worker
credential may also list further exact `scopes` (1–64) so one executor fleet can serve
several tenants; each worker call selects one of them (see the
[worker protocol](API.md#multi-scope-worker-credentials)). Provision scoped credentials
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
compatibility conventions. The client exposes workflow and administrative calls,
capability discovery and acknowledged subscription consumers over read routes.
Worker, fleet inventory, lease, pool, lifecycle and authoring routes extend that
surface. The [OpenAPI document](priv/openapi.json) inventories all 105 HTTP operations;
response projections remain extensible. The original core routes are listed below.

Every request requires `Authorization: Bearer <credential>`. POST bodies require
`Content-Type: application/json`, are limited to 128 KiB, and reject missing or
unknown top-level fields. Input stays JSON; network fields never create atoms.
Successful responses use HTTP 200, including replay.

| Route | Request |
| --- | --- |
| `POST /v1/runs` | `command_id`, `workflow`, `version`, `host_run_id`, `input`; optional `session`, `priority` (`low`, `normal`, `high`, `critical`). A definition's flow limit gives 409 `flow_limit_reached`, `flow_queue_full` or `flow_backlog_full` |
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

## Run read tokens and CORS

To let a browser follow a run (the `loom-sdk/react` hooks), configure a secret
and the allowed origins:

```elixir
{Loom.Server, instance: ..., workflows: ..., authenticate: ...,
  read_tokens: [secret: {:env, "LOOM_READ_TOKEN_SECRET"}],
  cors: [origins: ["https://app.example.com"]]}
```

An application credential mints a token for one run with
`POST /v1/runs/:id/read-tokens` (optional `ttl_seconds`, 60 to 86,400; default
3,600), `Loom.Client.create_read_token/3`, `client.createReadToken` in JavaScript,
or `Loom.Server.ReadToken.mint/4` in the backend (up to 16 runs). The token
(`loom-read.` prefix) allows only `GET /v1/runs/:id` and `GET /v1/runs/:id/stream`
for its runs, until it expires. Every read still asks the host policy for `read`
with the minting context, so revoking that actor's access also stops its tokens.
The secret is at least 32 bytes; a list of secrets rotates (the first signs).

With `cors`, responses to an allowed `Origin` carry
`Access-Control-Allow-Origin` and preflight `OPTIONS` requests are answered
before authentication. Other origins get no CORS headers and a 403 preflight.

## Workflows as MCP tools

Agents that speak the [Model Context Protocol](https://modelcontextprotocol.io)
(Claude, ChatGPT, IDE agents, your own) can start durable workflows directly:
point them at `POST /v1/mcp` with the same bearer credential as the HTTP API.
It is Streamable HTTP with JSON responses (protocol 2025-11-25, 2025-06-18 or
2025-03-26), with `initialize`, `ping`, `tools/list` and `tools/call`.

- **One tool per workflow** the credential may submit, named after the workflow
  (`<name>_v<version>` when it has several versions), described by the
  definition's `description` and typed by its `input_schema`, so the model knows
  what to send.
- **A call starts a run** and waits up to 20 seconds. A finished run returns
  `structuredContent: {workflow_id, status, output}`, where `output` holds the final
  steps' outputs by step ID. Failed, cancelled, rejected and suspended runs are tool
  errors. A run still going returns its status, and `loom_get_run` (`workflow_id`,
  `wait_seconds` 0–25) reads and waits for it later.
- **Input that does not match `input_schema`** is a tool error naming the path
  and the rule, so the model can correct its call. Everything else is the normal
  submission: native authorization, flow control, limits, rate limits.
- **Retries:** the run identity derives from the `Mcp-Session-Id` the server
  returns on `initialize` and the JSON-RPC request ID, so a retried request
  reaches the same run. Without a session, every call starts a new run.

On a server that takes deployments (the durable server and `mix loom.serve` do), an agent
can also write workflows. `loom_workflow_guide` explains a definition, with an example and
the operations there are, and `loom_run_workflow` starts any version by name. With an
operator credential, `loom_deploy_workflow` and `loom_retire_workflow` change what is
deployed; a refusal lists every problem for the model to correct.

```json
{"mcpServers": {"loom": {"type": "http", "url": "https://loom.example.com/v1/mcp",
  "headers": {"Authorization": "Bearer <application token>"}}}}
```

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
[worker contract](API.md#discoverable-workers-and-reattachment). Dynamic worker
presence, trace propagation, bounded composition, stable-call accounting and resource
fencing, named-pool fairness and the Airlock integration are implemented. Storage
lifecycle and service recovery are also shipped; production use still needs
deployment-specific operating and provider evidence. Deploy schema 21 explicitly before starting this version.

## A folder of workflows, with no host to write

`Loom.Server.Service` runs a folder of workflow JSON and an `operations.json` on
PostgreSQL, configured by environment variables; the `loom_service` package is the same
as a release and a Docker image. See [run Loom for your workflows](../../docs/durable-server.md).
Write a host, as below, when you need your own scopes, policy or in-process operations.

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
[worker protocol](API.md#remote-worker-protocol). Live completions advance the
graph. Expiry preserves uncertainty. Restart defaults to explicit reconciliation;
`remote.recovery: :reattach` enables the eligible remote-only profile.

### Push endpoints

To run remote operations in HTTP functions (Vercel, Cloudflare Workers, Lambda,
Cloud Run) with no worker process polling, register push endpoints:

```elixir
{Loom.Server,
 instance: MyApp.Loom, workflows: workflows, authenticate: &MyApp.Auth.resolve/1,
 callback_url: "https://loom.example.com",
 push: [
   %{name: "agents", url: "https://agents.example.com/api/loom",
     secret: {:env, "LOOM_PUSH_SECRET"}, context: push_worker_context,
     operations: [{"agent.research", "1"}], labels: %{"runtime" => "vercel"},
     max_concurrency: 16, timeout_ms: 300_000}
 ]}
```

A dispatcher per endpoint is an ordinary remote worker acting as `context` (give it
a dedicated actor). It discovers, claims and starts attempts, renews their leases,
and POSTs each one, signed with the [Standard Webhooks](https://www.standardwebhooks.com/)
scheme. The body holds the frozen envelope, the invocation deadline
(`timeout_ms`, at most the operation deadline), the `callback_url` and an attempt
token. That token only reaches its own attempt's `journal_begin`, `journal_commit`,
`stream_emit`, `status` and `complete` routes, until shortly after the deadline,
and it is verifiable on any node that has the endpoint's secret. The function
answers 200 with a completion (`outcome`, `output`, `receipt_ref`, ...).

| Endpoint result | Recorded as |
| --- | --- |
| 200 with a completion (at most 128 KiB) | That completion |
| 202 Accepted | The function completes the attempt itself with its token; the lease is kept until it does, or `uncertain` once the token expires |
| Request never sent (connection refused, DNS failure, refused address, TLS failure) | Invoked again for the same attempt with backoff; `failed` with `endpoint_unreachable` once the deadline nears |
| 429 or 503 with `throttle: :not_started` | Invoked again for the same attempt after `Retry-After` (1–60 s, default 5) |
| Any other status, a timeout, a reset, an oversized or invalid body | `uncertain` with reason `executor_failed` |

Use `throttle: :not_started` only for platforms that document their 429 and 503
responses as returned without invoking the function (AWS Lambda throttling, for
example); by default they are a lost invocation.

`uncertain` follows the usual rules: for a journaled operation whose open calls are
all `read_only` or `idempotent_mutation`, Loom starts a new attempt at once (and
invokes the endpoint again, which reuses the recorded calls); otherwise the run
suspends for inspection. Push endpoints should therefore run journaled operations.

URLs must use HTTPS except on loopback, and are never followed through redirects.
Each invocation resolves the host once, refuses private, loopback, link-local and
reserved addresses (unless `allow_private: true`, implied for a loopback URL), and
connects to the address it checked, so DNS cannot redirect it afterwards; TLS still
verifies the certificate against the configured host name. `cacerts` (DER list)
replaces the system trust store for an endpoint behind a private CA.
`secret` is `whsec_`-prefixed base64 (as Standard Webhooks tools generate), raw
bytes of at least 16, `{:env, name}`, or a list while rotating (the first signs).
Without `callback_url`, functions are told the listener's own address, which suits
loopback tests only. With push endpoints, the `Loom.Server` child is a supervisor;
`Loom.Server.listener/1` returns its listener. `Loom.Server.Push.stats/1` and
`Loom.Server.Push.prometheus/1` report invocations by result, in-flight counts and
latency per endpoint, for a scrape endpoint the host owns. Each attempt records how
the endpoint answered in `remote_worker.push` (endpoint, invocation count, HTTP
status, latency, result and error) and the claiming dispatcher in
`remote_worker.worker_instance`. Dispatchers report presence, so endpoints appear in
the worker inventory under their actor; with several nodes, one holds the row at a
time. The [platform guide](../../docs/push-endpoints.md) covers Vercel, Cloudflare,
Lambda and container setups. Serve invocations with the
JavaScript SDK's [`createPushHandler`](../loom_js/README.md#serve-push-invocations) or
the Python SDK's [`PushHandler`](../loom_python/README.md#serve-push-invocations).

See [execution primitives](../../docs/execution-primitives.md) for bounded loops, named signals, native child
workflows, stable-call accounting, resource fencing, worker inventory and tracing.

Current operation guides: [runtime admission](../../docs/runtime-admission.md),
[storage lifecycle](../../docs/storage-lifecycle.md),
[service operations](../../docs/service-operations.md) and
[coordinator HA](../../docs/high-availability.md). The current runtime requires
PostgreSQL schema **21**; migrations are explicit administration.
