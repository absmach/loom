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

The client implements 33 of the 51 existing main SDK methods. Alongside run and
evidence reads, it supports sessions, summaries/history, attention, event feeds,
recovery and delayed retries, bulk commands/receipts and recurring schedules.
Options may be keyword lists or string-keyed maps; structured `session` and `types`
options are JSON-encoded automatically. Path components are URL-encoded. See the
[API reference](../loom_server/API.md) for every method, body, filter, pagination
rule and error, and the [coverage ledger](../../docs/internal/design/service-api-coverage.md)
for the 18 remaining facade methods and future worker contracts.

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
TLS uses OTP peer/hostname verification defaults. Redirects and automatic retries
are disabled. HTTP errors return `{:error, %{status: code, response: json}}`;
transport failures return `{:error, %{reason: :transport_error, detail: reason}}`.
A timeout is an unknown command outcome: replay the identical command with its
original ID and scope to recover its receipt. Do not mint a new ID as an HTTP retry.
Keep application submission intents in its own transactional outbox.
