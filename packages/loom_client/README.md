# Loom Client

An Elixir HTTP client for the [Loom Server API](../loom_server/README.md), depending
only on Jason and OTP HTTP/TLS libraries, not the engine or database.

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

The client covers all 51 existing main SDK methods, including administrative controls,
attempt reports, measurements, usage corrections, child submission and acknowledged
event/activity subscriptions. `capabilities/1` is an additional service method.
This does not include future remote-worker or agent-loop contracts.
Options may be keyword lists or string-keyed maps; structured `session`, `types` and `metrics`
options are JSON-encoded automatically. Path components are URL-encoded. See the
[API reference](../loom_server/API.md) for every method, body, filter, pagination
rule and error, and the [coverage ledger](../../docs/internal/design/service-api-coverage.md)
for precise coverage and future worker contracts. The independent package still
depends only on Jason and OTP HTTP/TLS libraries.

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
at dispatch. They support UTC intervals/cron and manual triggers of paused templates.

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

`Loom.Client.Worker` adds six methods without an engine dependency: `pending`,
`claim`, `start`, `heartbeat`, `complete`, `status`. Use a separate worker credential
and JSON-keyed commands from the [worker contract](../loom_server/API.md#remote-worker-protocol-s2a).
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
restart/expiry. Application reconciliation remains explicit. The
[separate-VM example](../../examples/service_host/README.md) demonstrates coding and
non-coding fixtures, durable completion replay and server restart without repeating
a fixture effect. It is not a production worker process supervisor.
