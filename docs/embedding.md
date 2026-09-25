# Embed Loom in your application

Use this guide for the first integration. The [SDK reference](../packages/loom_elixir/README.md)
contains the full command, query, effect, budget, scheduling and subscription contracts.

## Run the small tutorial

From the repository root:

```sh
cd packages/loom_elixir
mix deps.get
mix run ../../docs/examples/first_workflow.exs
```

The [complete script](examples/first_workflow.exs) defines an operation and a narrowly
scoped tutorial policy, starts an explicit ETS instance, submits a two-operation
workflow, approves its gate and checks command replay. It prints the completed run
ID. It uses no database, model CLI, file mutation or network service. ETS is chosen
only for this disposable walkthrough; state disappears when the script exits.

## Add the dependency

In your host's `mix.exs` dependencies:

```elixir
{:loom_elixir, path: "../loom/packages/loom_elixir"}
```

For a Git dependency, select an exact tested commit:

```elixir
{:loom_elixir,
 git: "https://github.com/absmach/loom.git",
 ref: "REPLACE_WITH_A_COMMIT_SHA",
 subdir: "packages/loom_elixir"}
```

Keep the complete checkout and commit the host's `mix.lock`. The SDK's native
engine dependencies live in sibling directories. The SDK requires neither Loom
Code nor a coding process helper.

## Register an operation

```elixir
defmodule MyApp.Normalize do
  @behaviour Loom.Operation

  @impl true
  def execute(envelope, _options) do
    text = envelope.input["workflow"]["text"]
    Loom.Operation.result(envelope, :completed, %{"text" => String.trim(text)})
  end
end

operations = %{
  {"document.normalize", "1"} => %{
    module: MyApp.Normalize, options: %{}, effect: :read_only
  }
}
```

Register modules, options and effect classes in trusted application configuration.
Change the operation version when semantics or recovery compatibility change.
Existing retained work must still resolve its original registered version.
Use a mutation/billable classification for operations that write files, call a
billable service or change business state.

## Build and submit a graph

```elixir
workflow =
  Loom.Workflow.new("normalize-document",
    definition_version: "1",
    policy_version: "1",
    limits: %{
      max_steps: 4, max_attempts: 1, max_duration_ms: 60_000,
      max_output_bytes: 4096, max_cost_microunits: 0
    })
  |> Loom.Workflow.operation("normalize", "document.normalize", "1")
  |> Loom.Workflow.gate("accept", "document.accept", dependencies: ["normalize"])

{:ok, _} = Loom.Workflow.validate(workflow)
command = Loom.Workflow.submission(workflow, "submit-42", "document-42", %{"text" => " hello "})
{:ok, submitted} = Loom.submit(MyApp.Loom, trusted_context, command)
{:ok, snapshot} = Loom.get(MyApp.Loom, trusted_context, submitted.workflow_id)
```

`trusted_context` is constructed by your authenticated host, as described in
[Core concepts](concepts.md#host-instance-and-scope). Validation checks structure;
submission additionally checks registered operations and current authorization.
Submission is asynchronous: its receipt does not mean the workflow has completed.
Use queries or subscriptions to observe progress. `Loom.Testing.await_status/5` is
useful in bounded tests, not as a request-handler loop for long-running work.

## Approve, cancel and subscribe

Build decisions from a fresh, authorized waiting snapshot:

```elixir
{:ok, decision} =
  Loom.Workflow.decision(snapshot, "accept", "approve-42", :approve, verified_receipt)
{:ok, receipt} = Loom.decide_gate(MyApp.Loom, trusted_context, decision)
```

`verified_receipt` is supplied and checked by your host's approval system. Store
command identity and receipts with the product request. If a response is lost,
inspect or replay the same command; do not mint a new ID as a timeout workaround.
Cancellation similarly uses `Loom.Workflow.cancellation(snapshot, command_id, reason)`
and `Loom.cancel/3`. It is a command whose accepted outcome must still be observed.

A subscription is local and scoped:

```elixir
{:ok, subscription} =
  Loom.subscribe(MyApp.Loom, trusted_context, submitted.workflow_id, limit: 100)

receive do
  {:loom_events, ^subscription, events, cursor} ->
    # Apply this page before acknowledging it.
    IO.inspect(events)
    :ok = Loom.Subscription.ack(subscription, cursor)
  {:loom_subscription_error, ^subscription, error} ->
    IO.inspect(error)
after
  5_000 -> :no_page_yet
end

GenServer.stop(subscription)
```

Real consumers keep receiving pages, stop subscriptions when their owner exits,
and recover expired cursors from a fresh snapshot. A subscription delivers events;
it does not authorize commands or provide external durable message delivery.

## Make the host durable

1. Provision PostgreSQL and separate migration/runtime roles.
2. Explicitly migrate the schema and grant runtime access before application startup.
3. Have a host-owned storage process start and monitor a finite named pool.
4. Start the Loom instance with `storage: {:postgres, pool}` and a stable `id`.
5. Keep the SDK's temporary PostgreSQL child behavior. Pool/ownership loss must
   stop dependent work; explicitly restart the host after investigating it.
6. Stop instances before closing their pool. Keep receipt/signing authority stable
   across deploys and restores.

The [two-instance example](../examples/embedded_host/README.md) is the complete
implementation to adapt. In particular, read its
[application supervisor](../examples/embedded_host/lib/embedded_host/application.ex)
and [storage owner](../examples/embedded_host/lib/embedded_host/storage.ex).
They resolve the pool at child startup and use significant temporary children so
pool or instance loss stops the host. A detached `start_pool` call without a
lifecycle owner is not the complete production supervision design.

## Integration checklist

Before exposing commands to users, replace the tutorial policy with current
identity/permission checks; verify exact approval and effect receipts; bound all
inputs; classify operations correctly; redact activity; authenticate artifact
routes; and preserve command IDs across request retries. Keep secrets and process
configuration out of workflow inputs and outputs.

Add [the dashboard](../packages/loom_dashboard/README.md) inside your authenticated
Phoenix host. Test scope isolation, denied commands, duplicate requests and your
operation's recovery behavior. Choose focused checks from the
[developer testing guide](internal/testing.md).
