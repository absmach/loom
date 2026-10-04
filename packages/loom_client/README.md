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

The client also provides `list/2`, `attempts/3`, `attempt/4`, `activity/5`, `spans/5`
and `child_runs/5`. Options may be keyword lists or string-keyed maps. Path components
are URL-encoded. See the [API reference](../loom_server/API.md) for all filters,
paging conventions, evidence limits and errors.

```elixir
{:ok, page} = Loom.Client.list(client, order: :created_desc, limit: 20)
{:ok, attempts} = Loom.Client.attempts(client, id, include_waits: true)
# Use an operation row's step and attempt identity, not a wait or gate row.
{:ok, spans} = Loom.Client.spans(client, id, step_id, attempt_id, limit: 20)
```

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
