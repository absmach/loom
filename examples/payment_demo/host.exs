# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

# The Loom service for the payment demo (see README.md). Run from
# packages/loom_server with PORT set; prints "LOOM_READY <port>" once it accepts
# requests.
#
# Storage is in memory unless LOOM_PG_DATABASE is set; then it uses that
# PostgreSQL database (LOOM_PG_HOST, LOOM_PG_PORT, LOOM_PG_USERNAME,
# LOOM_PG_PASSWORD), which must already be migrated.
defmodule PaymentDemo.Policy do
  def authorize(_, _, _, _), do: :allow
end

defmodule PaymentDemo.Remote do
  def execute(_, _), do: raise("payment demo operations run on remote workers")
end

limits = %{
  max_steps: 8,
  max_attempts: 3,
  max_duration_ms: 300_000,
  max_output_bytes: 8192,
  max_cost_microunits: 0
}

remote = fn effect, extra ->
  Map.merge(%{module: PaymentDemo.Remote, options: %{}, effect: effect, dispatch: :remote}, extra)
end

# Charge the card, then ship. The charge registers its refund in code, next to
# the call (see demo.py), so a run that fails after charging is refunded.
checkout =
  Loom.Workflow.new("checkout", definition_version: "1", policy_version: "1", limits: limits)
  |> Loom.Workflow.operation("charge", "payments.charge", "1")
  |> Loom.Workflow.operation("ship", "shipping.ship", "1", dependencies: ["charge"])

storage =
  case System.get_env("LOOM_PG_DATABASE") do
    nil ->
      :ets

    database ->
      config = %{
        host: System.get_env("LOOM_PG_HOST", "127.0.0.1"),
        port: String.to_integer(System.get_env("LOOM_PG_PORT", "5432")),
        database: database,
        username: System.get_env("LOOM_PG_USERNAME", "loom_runtime"),
        password: System.fetch_env!("LOOM_PG_PASSWORD"),
        tls: :local
      }

      {:ok, pool} = Loom.Postgres.start_pool(:payment_demo_pool, config)
      {:postgres, pool}
  end

port = String.to_integer(System.fetch_env!("PORT"))
lease = String.to_integer(System.get_env("LEASE_MS", "3000"))

context = fn actor ->
  %{
    schema_version: 1,
    scope: %{application: "shop", tenant: "demo", resource: "orders"},
    actor: %{id: actor, authority_ref: actor}
  }
end

children = [
  {Loom,
   id: "payment-demo",
   name: PaymentDemo.Instance,
   storage: storage,
   remote: %{recovery: String.to_existing_atom(System.get_env("LOOM_REMOTE_RECOVERY", "explicit"))},
   authorization: %{module: PaymentDemo.Policy, options: %{}},
   operations: %{
     # A worker that stops renewing loses the call after 3 s, not the default 30 s.
     {"payments.charge", "1"} => remote.(:idempotent_mutation, %{journaled: true, lease_ms: lease}),
     {"payments.refund", "1"} => remote.(:idempotent_mutation, %{journaled: true, lease_ms: lease}),
     {"shipping.ship", "1"} => remote.(:idempotent_mutation, %{})
   }},
  {Loom.Server,
   instance: PaymentDemo.Instance,
   workflows: %{{"checkout", "1"} => checkout},
   http: [port: port, ip: {127, 0, 0, 1}],
   authenticate: fn
     "app" -> {:ok, %{context: context.("shop"), workflows: [{"checkout", "1"}], roles: [:application]}}
     "worker" -> {:ok, %{context: context.("worker"), workflows: [{"checkout", "1"}], roles: [:worker]}}
     _ -> :error
   end}
]

{:ok, _} = Supervisor.start_link(children, strategy: :one_for_one)
IO.puts("LOOM_READY #{port}")
Process.sleep(:infinity)
