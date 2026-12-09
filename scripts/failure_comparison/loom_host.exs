# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

# Loom service for the failure comparison (run from packages/loom_server with
# PORT and REVOKE_FILE set). Documented defaults: in-memory storage, 30 s lease,
# no recovery options. The policy denies the starter's `execute` once
# REVOKE_FILE exists (scenario C: the starter's access is revoked mid-run).
defmodule FailureComparison.Policy do
  def authorize(:execute, %{actor: %{id: "starter"}}, _, %{revoke_file: file}) do
    if File.exists?(file), do: :deny, else: :allow
  end

  def authorize(_, _, _, _), do: :allow
end

defmodule FailureComparison.Remote do
  def execute(_, _), do: raise("the comparison agent runs on a remote worker")
end

port = String.to_integer(System.fetch_env!("PORT"))
revoke_file = System.fetch_env!("REVOKE_FILE")

limits = %{
  max_steps: 8,
  max_attempts: 3,
  max_duration_ms: 600_000,
  max_output_bytes: 8192,
  max_cost_microunits: 0
}

agent =
  Loom.Workflow.new("agent", definition_version: "1", policy_version: "1", limits: limits)
  |> Loom.Workflow.operation("agent", "agent.run", "1")

context = fn actor ->
  %{
    schema_version: 1,
    scope: %{application: "comparison", tenant: "demo", resource: "agents"},
    actor: %{id: actor, authority_ref: actor}
  }
end

children = [
  {Loom,
   id: "failure-comparison",
   name: FailureComparison.Instance,
   storage: :ets,
   authorization: %{module: FailureComparison.Policy, options: %{revoke_file: revoke_file}},
   operations: %{
     {"agent.run", "1"} => %{
       module: FailureComparison.Remote,
       options: %{},
       effect: :billable,
       dispatch: :remote,
       journaled: true
     }
   }},
  {Loom.Server,
   instance: FailureComparison.Instance,
   workflows: %{{"agent", "1"} => agent},
   http: [port: port, ip: {127, 0, 0, 1}],
   authenticate: fn
     "starter" -> {:ok, %{context: context.("starter"), workflows: [{"agent", "1"}], roles: [:application]}}
     "worker" -> {:ok, %{context: context.("worker"), workflows: [{"agent", "1"}], roles: [:worker]}}
     _ -> :error
   end}
]

{:ok, _} = Supervisor.start_link(children, strategy: :one_for_one)
IO.puts("LOOM_READY #{port}")
Process.sleep(:infinity)
