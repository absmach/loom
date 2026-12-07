# Loom Client

An Elixir HTTP client for the [Loom Server API](../loom_server/README.md), depending
on Jason, shared `loom_trace` support and OTP HTTP/TLS libraries, without an engine
or database dependency.

```elixir
{:loom_client, path: "../loom/packages/loom_client"}
```

```elixir
client = %{url: "https://loom.example", token: System.fetch_env!("LOOM_TOKEN")}
command = %{
  "command_id" => "stable-request-id",
  "workflow" => "generate",
  "version" => "1",
  "host_run_id" => "product-request-id",
  "input" => %{"prompt" => "Build a tracker"}
}
{:ok, %{"workflow_id" => id}} = Loom.Client.submit(client, command)
{:ok, snapshot} = Loom.Client.get(client, id)
{:ok, page} = Loom.Client.events(client, id, after_sequence: 0, limit: 100)
Loom.Client.cancel(client, id, %{
  "command_id" => "stable-cancel-id",
  "expected_revision" => snapshot["revision"],
  "reason" => "User cancelled"
})
```

The client covers the public workflow and administrative APIs, including controls,
attempt reports, measurements, usage corrections, child submission and acknowledged
event/activity subscriptions. `capabilities/1` is an additional service method.
Worker methods and the supervised worker runtime are supplied separately below.
Bounded loop, wait and child contracts are described in the execution-primitives guide below.
Options may be keyword lists or string-keyed maps; structured `session`, `types` and `metrics`
options are JSON-encoded automatically. Path components are URL-encoded. See the
[API reference](../loom_server/API.md) for every method, body, filter, pagination
rule and error, and the [coverage ledger](../../docs/archive/design/service-api-coverage.md)
for the original qualification scope. The independent package shares trace
propagation with the server but does not link the engine.

```elixir
{:ok, page} = Loom.Client.list(client, order: :created_desc, limit: 20)
{:ok, attempts} = Loom.Client.attempts(client, id, include_waits: true)
# Use an operation row's step and attempt identity, not a wait or gate row.
{:ok, spans} = Loom.Client.spans(client, id, step_id, attempt_id, limit: 20)
{:ok, issues} = Loom.Client.attention(client, kind: :approval_needed)
{:ok, sessions} = Loom.Client.sessions(client, session: %{namespace: "chat", id: "conversation"})
```

Recovery is explicit. Reconciliation requests inspection and leaves the run
suspended; use a reviewed snapshot's eligibility and revision for `retry` or
`resume`. Bulk commands require explicit targets and retain per-item outcomes.
`bulk_result` is passive; only an identical resubmission advances pending items.
Schedules reference host-registered workflow versions and recheck native permission
at dispatch. They support fixed UTC intervals, IANA timezone cron and manual
triggers of paused templates; see [scheduling](../../docs/scheduling.md).

`decide_gate/3` accepts reviewed gate evidence and revision fields from the server
reference. Responses use string keys. Persist `next_cursor` only after processing
the returned events; delivery may repeat.

The default request/connect timeout is 10 seconds (`timeout` in milliseconds).
TLS uses OTP peer/hostname verification defaults. Redirects and automatic command
retries (including OTP's `Retry-After` handling) are disabled. HTTP errors return `{:error, %{status: code, response: json}}`;
transport failures return `{:error, %{reason: :transport_error, detail: reason}}`.
A timeout is an unknown command outcome: replay the identical command with its
original ID and scope to recover its receipt. Do not mint a new ID as an HTTP retry.
Keep application submission intents in its own transactional outbox.

## Capabilities, roles and builders

```elixir
{:ok, capabilities} = Loom.Client.capabilities(client)
true = "subscribe" in capabilities["methods"]
true = "sse_pages" in capabilities["features"]

alias Loom.Client.Commands
{:ok, capacity} = Loom.Client.capacity(operator_client)
command = Commands.capacity(capacity, "reviewed-capacity-change", 8, "Increase local workers")
{:ok, receipt} = Loom.Client.set_capacity(operator_client, command)
```

The server's trusted resolver grants explicit `operator`, `accounting` and `reporter`
roles for sensitive routes. Native policy is always required as well. Capability
lists indicate supported methods for the role, not permission to act on every target.
Credentials resolve an exact scope; no caller-supplied scope override exists.

`Loom.Client.Commands` supplies submission, gate, revision, attempt/retry, cancellation,
bulk, schedule, administration, report and usage-correction builders for string-keyed
snapshots. They freeze the supplied evidence and explicit ID without fetching newer
state, granting authority or generating a new identity. Pass commands to the matching
client method; route identities are separate arguments. Use the reviewed attempt
report revision for reporting, and workflow revision for usage corrections.

## Subscriptions

```elixir
{:ok, subscription} = Loom.Client.subscribe(client, id, after_sequence: stored_cursor)
receive do
  {:loom_events, ^subscription, events, cursor} ->
    # Process/deduplicate events and durably store cursor before acknowledging.
    MyApp.Events.apply_and_checkpoint(id, events, cursor)
    :ok = Loom.Client.Subscription.ack(subscription, cursor)
  {:loom_subscription_error, ^subscription, error} ->
    MyApp.Events.recover(id, error)
end
# When the owner no longer needs the stream:
Loom.Client.Subscription.stop(subscription)
```

Activity subscriptions send `{:loom_activity, pid, page}`; acknowledge
`page["next_cursor"]`. Startup returns before the first HTTP read; authorization
failures arrive as subscription errors. One page may be outstanding, and subscriber
death stops the process. Successful SSE bodies are bounded at 1 MiB. Only transient
read failures reconnect automatically, with bounded retries/backoff and
`{:loom_subscription_retry, pid, details}` notifications. Expired cursors and activity
gaps stop for explicit application recovery; no history is silently skipped. See the
[full consumer contract](../loom_server/API.md#acknowledged-sse-consumers) for options.

The package can be validated independently with `mix test`. The service suite runs
these clients against real engine operations and a disposable PostgreSQL fixture.

## Independent remote workers

`Loom.Client.Worker` adds seven methods without an engine dependency: `discover`, `pending`,
`claim`, `start`, `heartbeat`, `complete`, `status`. Use a separate worker credential
and JSON-keyed commands from the [worker contract](../loom_server/API.md#remote-worker-protocol).
The frozen envelope carries generation and operation identity. Keep the claim ID,
effect receipt and exact completion body durably in the worker host; replay an HTTP
failure with those same values. The kit performs no automatic effect retries.

```elixir
alias Loom.Client.Worker
identity = %{"workflow_id" => run, "attempt_id" => attempt, "claim_id" => saved_claim_id}
{:ok, claim} = Worker.claim(worker_client, identity)
{:ok, start} = Worker.start(worker_client, identity)
# Check start["lease_until_unix_ms"] before beginning an effect.
# Renew with increasing sequences while executing; stop new effects on failure.
{:ok, lease} = Worker.heartbeat(worker_client, Map.put(identity, "sequence", 1))
```

Completion reports include `outcome`, `output`, `receipt_ref` and optional
`usage_microunits`. A recorded receipt is not proof of automatic continuation after
restart/expiry. Reconciliation remains explicit unless the host opts into eligible
remote-only workflow reattachment. The
[separate-VM example](../../examples/service_host/README.md) demonstrates coding and
non-coding fixtures, durable completion replay and server restart without repeating
a fixture effect.

### Supervised runtime

Add this child to a dedicated worker application:

```elixir
{Loom.Client.Worker.Runtime,
 name: MyWorker,
 client: %{url: "https://loom.example", token: fn -> MySecrets.worker_token() end},
 directory: "/var/lib/my-worker/loom",
 concurrency: 4,
 operations: %{{"generate", "1"} => {MyWorker.Generate, %{}}}}
```

The fixed adapter registry routes scoped discovery across workflows; applications
need not supply run IDs. Concurrency is 1–16, adapter registrations 1–32. The runtime
caps each HTTP request at one second, renews leases independently of callback work,
and uses the server's lease duration against a conservative local monotonic deadline.
Credential providers are called per request; keep the same server actor/scope when
rotating a worker's credential.

For operations registered with `journaled: true`, wrap each effect in
`Loom.Client.Worker.Runtime.step(control, key, effect, input, fun)`: recorded results
from an earlier attempt are returned without calling `fun`, and a lost lease with
only safe open entries starts the next attempt automatically.
`Runtime.sleep(control, key, ms)` and `Runtime.wait(control, key, signal, timeout_ms)`
pause the step without holding the worker: the first call ends the attempt as
`yielded`, and the call returns `:ok`, `{:ok, value}` or `:timeout` on the attempt
that resumes after it. `Runtime.spawn(control, key, name, input)` and
`Runtime.join(control, key, spawn_keys)` start declared child runs and wait for them
the same way. `Runtime.emit(control, channel, data)` appends to the run's output
stream, which applications read with `Loom.Client.stream(client, run, after: n)`.
`Runtime.respond(control, key, value)` answers a request that
`Loom.Client.send_request/3` delivered to a wait. The default HTTP adapter never
queues a request behind another on the same connection, so a long poll or a pending
request does not delay the client's other calls.

Implement `execute(envelope, control, options)` and optionally
`recover(envelope, options)`. Execute returns string-keyed `outcome`, `output`,
`receipt_ref`, optional `usage_microunits`, optional boolean `retryable` and optional
`retry_after_ms`. A `failed` outcome on a step with an automatic `retry` policy becomes
a new attempt after backoff (at least `retry_after_ms`) unless `retryable` is `false`.
Billable steps also need host consent and reported usage. Before effects, check
`Loom.Client.Worker.Runtime.allowed?(control)`. Handle
`{:loom_worker_cancel, reason}` by stopping new work and observing cleanup before
returning a cancelled result. The runtime allows one second for callback cleanup
following cancellation/lease loss; killing a callback never proves external cleanup.

The journal persists claim identity, execution intent and completion before the
corresponding action. After a crash, an execution intent invokes **only recover**,
which must inspect an authoritative effect receipt and return the original result,
or `:unknown`. The runtime never re-executes that intent. Unknowns stay blocked;
`Runtime.status(MyWorker)` exposes counts, and `Runtime.retry_blocked(MyWorker)`
explicitly retries inspection or delivery after the cause is resolved. Execute has
a ten-minute callback limit; recovery inspection has five seconds.

The journal requires Linux `flock` and `cat`, an exclusive persistent directory,
and a stable worker name and endpoint. It retains at most 128 entries and 16 MiB.
Its files contain envelopes/results but no bearer credential. Synced atomic file
replacement supports process-crash recovery; power-loss durability depends on the
host storage. Provider idempotency and resource fencing remain adapter obligations.

See [execution primitives](../../docs/execution-primitives.md) for bounded loops, named signals, native child
workflows, stable-call accounting, resource fencing, worker inventory and tracing.

Current operation guides: [runtime admission](../../docs/runtime-admission.md),
[storage lifecycle](../../docs/storage-lifecycle.md),
[service operations](../../docs/service-operations.md) and
[coordinator HA](../../docs/high-availability.md). The current runtime requires
PostgreSQL schema **21**; migrations are explicit administration.

## Workflow authoring discovery

`authoring_schema(client)`, `authoring_catalogue(client, limit: 20, cursor: "")`
and `validate_definition(client, json_definition)` expose the AF1 authoring path.
These calls neither register code nor grant execution permission. Submission can
include `"expected_definition_digest"` to bind it to reviewed registered source.
See [Authoring](../../docs/authoring.md) for tools and examples.
