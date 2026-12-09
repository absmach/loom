# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

# Disposable in-memory Loom service for the Python worker SDK integration tests.
# Prints "LOOM_READY <port>" once the HTTP server accepts requests, then runs until
# killed. Tokens: "app" (application role) and "worker" (worker role).
defmodule PythonHost.Policy do
  def authorize(_, _, _, _), do: :allow
end

defmodule PythonHost.NeverExecute do
  def execute(_, _), do: raise("remote dispatch invoked a local executor")
end

limits = %{
  max_steps: 16,
  max_attempts: 3,
  max_duration_ms: 300_000,
  max_output_bytes: 8192,
  max_cost_microunits: 0
}

remote = fn effect, journaled ->
  %{module: PythonHost.NeverExecute, options: %{}, effect: effect, dispatch: :remote, journaled: journaled}
end

leaf =
  Loom.Workflow.new("leaf", definition_version: "1", policy_version: "1", limits: limits)
  |> Loom.Workflow.operation("leaf", "leaf.echo", "1")

research =
  Loom.Workflow.new("research", definition_version: "1", policy_version: "1", limits: limits)
  |> Loom.Workflow.operation("agent", "agent.research", "1",
    spawn: %{max_children: 8, definitions: [%{name: "leaf", definition: leaf}]}
  )

# Pushed to an HTTP function when the test runner sets LOOM_PUSH_PORT.
pushed =
  Loom.Workflow.new("push_research", definition_version: "1", policy_version: "1", limits: limits)
  |> Loom.Workflow.operation("agent", "push.agent", "1")

pushed_py =
  Loom.Workflow.new("push_py", definition_version: "1", policy_version: "1", limits: limits)
  |> Loom.Workflow.operation("agent", "push.py", "1")

context = fn actor ->
  %{
    schema_version: 1,
    scope: %{application: "python", tenant: "sdk", resource: "runs"},
    actor: %{id: actor, authority_ref: actor}
  }
end

children = [
  {Loom,
   id: "python-sdk-#{System.unique_integer([:positive])}",
   name: PythonHost.Instance,
   storage: :ets,
   authorization: %{module: PythonHost.Policy, options: %{}},
   operations: %{
     {"agent.research", "1"} => remote.(:billable, true),
     {"leaf.echo", "1"} => remote.(:read_only, false),
     {"push.agent", "1"} => remote.(:billable, true),
     {"push.py", "1"} => remote.(:billable, true)
   }},
  {Loom.Server,
   instance: PythonHost.Instance,
   workflows: %{
     {"research", "1"} => research,
     {"push_research", "1"} => pushed,
     {"push_py", "1"} => pushed_py
   },
   push:
     (case System.get_env("LOOM_PUSH_PORT") do
        nil ->
          []

        port ->
          [
            %{
              name: "js",
              url: "http://127.0.0.1:#{port}/loom",
              secret: System.fetch_env!("LOOM_PUSH_SECRET"),
              context: context.("push:js"),
              operations: [{"push.agent", "1"}],
              timeout_ms: 30_000
            },
            %{
              name: "py",
              url: "http://127.0.0.1:#{System.fetch_env!("LOOM_PUSH_PY_PORT")}/loom",
              secret: System.fetch_env!("LOOM_PUSH_SECRET"),
              context: context.("push:py"),
              operations: [{"push.py", "1"}],
              timeout_ms: 30_000
            }
          ]
      end),
   http: [port: 0, ip: {127, 0, 0, 1}],
   authenticate: fn
     "app" -> {:ok, %{context: context.("app"), workflows: [{"research", "1"}, {"push_research", "1"}, {"push_py", "1"}], roles: [:application]}}
     "worker" -> {:ok, %{context: context.("worker"), workflows: [{"research", "1"}], roles: [:worker]}}
     _ -> :error
   end}
]

{:ok, supervisor} = Supervisor.start_link(children, strategy: :one_for_one)

{_, server, _, _} =
  Enum.find(Supervisor.which_children(supervisor), fn {id, _, _, _} -> id != Loom end)

{:ok, {_, port}} = ThousandIsland.listener_info(Loom.Server.listener(server))
IO.puts("LOOM_READY #{port}")
Process.sleep(:infinity)
