defmodule Loom.OutboxTest do
  use ExUnit.Case, async: false

  test "public sender API preserves delivery and cancellation intent across restart" do
    previous = Application.get_env(:mnesia, :dir)
    dir = Path.join(System.tmp_dir!(), "loom-sdk-outbox-#{System.unique_integer([:positive])}")
    Application.put_env(:mnesia, :dir, String.to_charlist(dir))

    try do
      :ok = :mnesia.create_schema([node()])
      {:ok, _} = Application.ensure_all_started(:mnesia)
      options = %{limit: 2, max_attempts: 2, retry_delay_ms: 0}
      {:ok, sender} = Loom.Outbox.open(:sdk_outbox, options)
      {:ok, receiver} = Loom.Effects.open(:sdk_receiver, 2)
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

      cancelled = %{envelope | operation_id: "cancelled"}
      assert {:ok, %{state: :pending}} = Loom.Outbox.enqueue(sender, envelope, "receiver")
      assert {:ok, _} = Loom.Outbox.enqueue(sender, cancelled, "receiver")

      assert {:ok, %{intent: :fence, state: :uncertain, result: :undefined}} =
               Loom.Outbox.request_cancel(sender, cancelled)

      callbacks = %{
        authorize: fn _, "receiver", _ -> :ok end,
        deliver: fn
          :deliver, "receiver", original ->
            {:ok, _} = Loom.Effects.accept(receiver, original)
            Loom.Effects.complete(receiver, original, fn -> %{"saved" => true} end)

          :fence, "receiver", original ->
            Loom.Effects.fence(receiver, original)
        end,
        verify: fn _, "receiver", original, result ->
          Loom.Effects.inspect(receiver, original) == {:ok, result}
        end
      }

      lost = Map.put(callbacks, :verify, fn _, _, _, _ -> false end)

      assert {:ok, %{state: :uncertain, attempts: 1, last_error: :unverified_result}} =
               Loom.Outbox.dispatch(sender, envelope, lost)

      :ok = Application.stop(:mnesia)
      {:ok, _} = Application.ensure_all_started(:mnesia)
      assert {:ok, ^sender} = Loom.Outbox.open(:sdk_outbox, options)
      assert {:ok, ^receiver} = Loom.Effects.open(:sdk_receiver, 2)
      assert {:ok, pending} = Loom.Outbox.pending(sender)
      assert length(pending) == 2

      assert {:ok, %{state: :settled, attempts: 2, result: %{outcome: :completed}} = done} =
               Loom.Outbox.dispatch(sender, envelope, callbacks)

      assert {:ok, ^done} = Loom.Outbox.inspect(sender, envelope)

      assert {:ok, %{state: :settled, fence_attempts: 1, result: %{outcome: :cancelled}}} =
               Loom.Outbox.dispatch(sender, cancelled, callbacks)

      assert {:ok, %{outcome: :cancelled}} = Loom.Effects.accept(receiver, cancelled)
      assert {:ok, []} = Loom.Outbox.pending(sender)

      assert {:error, :capacity_exhausted} =
               Loom.Outbox.enqueue(sender, %{envelope | operation_id: "third"}, "receiver")
    after
      Application.stop(:mnesia)

      if previous,
        do: Application.put_env(:mnesia, :dir, previous),
        else: Application.delete_env(:mnesia, :dir)

      File.rm_rf!(dir)
    end
  end
end
