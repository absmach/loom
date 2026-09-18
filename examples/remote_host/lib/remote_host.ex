defmodule RemoteHost do
  @moduledoc "An isolated example embedding Loom with a durable authenticated receiver adapter."
  def context,
    do: %{
      schema_version: 1,
      scope: %{application: "remote-host", tenant: "example", resource: "document"},
      actor: %{id: "operator", authority_ref: "example-grant"}
    }

  def start_sender(config) do
    Supervisor.start_link(
      [
        {Task.Supervisor, name: RemoteHost.Dispatchers, max_children: 4},
        {RemoteHost.Sender, config},
        {Loom,
         id: "remote-host",
         name: RemoteHost.Loom,
         storage: :mnesia,
         capacity: %{max_outstanding: 8},
         budget_microunits: 40,
         authorization: %{module: RemoteHost.Policy, options: %{}},
         executor_inventory: %{
           module: RemoteHost.ExecutorInventory,
           options: %{}
         },
         operations: %{
           {"remote.write", "1"} => %{
             module: RemoteHost.Operation,
             options: %{},
             effect: :idempotent_mutation,
             dispatch: :submit,
             reserve_microunits: 5
           }
         }}
      ],
      strategy: :rest_for_one
    )
  end

  def start_receiver(secret, options \\ []) do
    Supervisor.start_link(
      [
        {Task.Supervisor, name: RemoteHost.Connections, max_children: 17},
        {RemoteHost.Receiver, Keyword.put(options, :secret, secret)}
      ],
      strategy: :rest_for_one
    )
  end

  def start_storage(directory) do
    if :mnesia.system_info(:is_running) != :no,
      do: raise("start this example in a fresh VM with Mnesia stopped")

    Application.put_env(:mnesia, :dir, String.to_charlist(directory))
    File.mkdir_p!(directory)

    case :mnesia.create_schema([node()]) do
      :ok -> :ok
      {:error, {_, {:already_exists, _}}} -> :ok
    end

    {:ok, _} = Application.ensure_all_started(:mnesia)
    :ok
  end

  # Fixture authority backend. Real hosts resolve current grants from their own
  # identity system; never store bearer credentials in operation envelopes.
  def allowed?(boundary, action),
    do: Map.get(Application.get_env(:remote_host, :permissions, %{}), {boundary, action}, true)

  def set_permission(boundary, action, allowed) do
    Application.put_env(
      :remote_host,
      :permissions,
      Map.put(Application.get_env(:remote_host, :permissions, %{}), {boundary, action}, allowed)
    )
  end

  def definition do
    Loom.Workflow.new("remote-write",
      definition_version: "1",
      policy_version: "1",
      limits: %{
        max_steps: 1,
        max_attempts: 1,
        max_duration_ms: 60_000,
        max_output_bytes: 4096,
        max_cost_microunits: 5
      }
    )
    |> Loom.Workflow.operation("write", "remote.write", "1")
  end

  def submit(id),
    do:
      Loom.submit(RemoteHost.Loom, context(), Loom.Workflow.submission(definition(), id, id, %{}))
end
