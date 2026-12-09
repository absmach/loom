# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.OutboxPostgresTest do
  use ExUnit.Case, async: false
  @moduletag skip: System.get_env("LOOM_PG_OUTBOX_TEST") != "1"

  test "sender claims commit before transport to a separate PostgreSQL receiver" do
    config = %{
      host: "127.0.0.1",
      port: String.to_integer(System.fetch_env!("LOOM_PG_TEST_PORT")),
      username: "loom_runtime",
      password: System.fetch_env!("LOOM_PG_TEST_RUNTIME_PASSWORD"),
      tls: :local
    }

    {:ok, sender} =
      Loom.Postgres.start_pool(:sdk_sender, Map.put(config, :database, "loom_pg4_sender"))

    {:ok, receiver} =
      Loom.Postgres.start_pool(:sdk_receiver, Map.put(config, :database, "loom_pg4_receiver"))

    try do
      {:ok, outbox} = Loom.Outbox.open({:postgres, sender, "sdk-outbox"}, %{retry_delay_ms: 0})
      {:ok, effects} = Loom.Effects.open_receiver({:postgres, receiver, "sdk-outbox"})
      {:ok, receiver_id} = Loom.Effects.receiver_identity(effects)
      {:ok, digest} = :loom_protocol.digest(:payload, %{schema_version: 1, value: %{}})

      envelope = %{
        schema_version: 1,
        instance_id: "sdk",
        scope: %{application: "host", tenant: "tenant", resource: "resource"},
        workflow_id: "workflow",
        task_id: "task",
        attempt_id: "attempt",
        operation_id: "sdk-operation",
        generation: 1,
        operation: "write",
        operation_version: "1",
        effect: :idempotent_mutation,
        input: %{},
        input_digest: digest,
        deadline_unix_ms: System.system_time(:millisecond) + 60_000,
        max_output_bytes: 4096
      }

      callbacks = %{
        authorize: fn _, ^receiver_id, _ ->
          refute :loom_pg_tx.active()
          :ok
        end,
        deliver: fn action, ^receiver_id, original ->
          refute :loom_pg_tx.active()
          assert {:ok, %{attempts: 1, state: :uncertain}} = Loom.Outbox.inspect(outbox, original)

          case action do
            :deliver ->
              {:ok, _} = Loom.Effects.accept(effects, original)
              Loom.Effects.complete(effects, original, fn _ -> %{"saved" => true} end)

            :fence ->
              Loom.Effects.fence(effects, original)
          end
        end,
        verify: fn _, ^receiver_id, original, result ->
          Loom.Effects.inspect(effects, original) == {:ok, result}
        end
      }

      assert {:ok, queued} = Loom.Outbox.enqueue(outbox, envelope, receiver_id)
      assert {:ok, [^queued]} = Loom.Outbox.pending(outbox)

      assert {:ok, %{state: :settled, attempts: 1} = done} =
               Loom.Outbox.dispatch(outbox, envelope, callbacks)

      assert {:ok, ^done} = Loom.Outbox.dispatch(outbox, envelope, callbacks)
      assert {:ok, ^done} = Loom.Outbox.request_cancel(outbox, envelope)
      assert {:ok, []} = Loom.Outbox.pending(outbox)

      assert {:ok, reopened} = Loom.Effects.open_receiver({:postgres, receiver, "sdk-outbox"})
      assert {:ok, ^receiver_id} = Loom.Effects.receiver_identity(reopened)
      assert {:ok, receipt} = Loom.Effects.inspect(reopened, envelope)
      assert {:ok, ^receipt} = Loom.Effects.cancel(reopened, envelope)
      assert {:ok, ^receipt} = Loom.Effects.fence(reopened, envelope)

      assert {:ok, ^outbox} =
               Loom.Outbox.open({:postgres, sender, "sdk-outbox"}, %{retry_delay_ms: 0})
    after
      Loom.Postgres.stop_pool(sender)
      Loom.Postgres.stop_pool(receiver)
    end
  end
end
