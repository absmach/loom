# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.EffectsPostgresTest do
  use ExUnit.Case, async: false

  @moduletag skip: System.get_env("LOOM_PG_EFFECTS_TEST") != "1"

  test "PostgreSQL SDK callback shares the receipt connection and expires on return" do
    config = %{
      host: "127.0.0.1",
      port: String.to_integer(System.fetch_env!("LOOM_PG_TEST_PORT")),
      database: "loom_pg4_effects",
      username: "loom_runtime",
      password: System.fetch_env!("LOOM_PG_TEST_RUNTIME_PASSWORD"),
      tls: :local
    }

    {:ok, pool} = :loom_pg_pool.start(:sdk_effect_pool, config)

    try do
      {:ok, handle} = Loom.Effects.open({:postgres, pool, "sdk-effects"}, 2)
      {:ok, digest} = :loom_protocol.digest(:payload, %{schema_version: 1, value: %{}})

      envelope = %{
        schema_version: 1,
        instance_id: "sdk",
        scope: %{application: "host", tenant: "tenant", resource: "resource"},
        workflow_id: "workflow",
        task_id: "task",
        attempt_id: "attempt",
        operation_id: "operation",
        generation: 1,
        operation: "write",
        operation_version: "1",
        effect: :idempotent_mutation,
        input: %{},
        input_digest: digest,
        deadline_unix_ms: System.system_time(:millisecond) + 60_000,
        max_output_bytes: 4096
      }

      assert {:ok, %{outcome: :running}} = Loom.Effects.accept(handle, envelope)

      assert {:ok, receipt} =
               Loom.Effects.complete(handle, envelope, fn tx ->
                 Process.put(:effect_tx, tx)

                 assert {:ok, 1} =
                          Loom.Effects.query(
                            tx,
                            "INSERT INTO public.host_values(key,value) VALUES($1,$2)",
                            ["sdk", 42]
                          )

                 %{"saved" => true}
               end)

      assert receipt.outcome == :completed
      assert {:ok, ^receipt} = Loom.Effects.inspect(handle, envelope)
      assert {:ok, ^receipt} = Loom.Effects.cancel(handle, envelope)
      assert {:ok, ^receipt} = Loom.Effects.fence(handle, envelope)

      assert {:ok, ^receipt} =
               Loom.Effects.complete(handle, envelope, fn _ -> flunk("replayed") end)

      tx = Process.delete(:effect_tx)

      assert catch_throw(Loom.Effects.query(tx, "SELECT 1")) ==
               {:loom_host_transaction, :invalid_transaction_context}

      assert {:ok, _, [{42}]} =
               :loom_pg_pool.with_connection(pool, fn connection ->
                 :loom_pg_connection.query(
                   connection,
                   "SELECT value FROM public.host_values WHERE key=$1",
                   ["sdk"]
                 )
               end)
    after
      :loom_pg_pool.stop(pool)
    end
  end
end
