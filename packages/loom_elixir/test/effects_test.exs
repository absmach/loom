defmodule Loom.EffectsTest do
  use ExUnit.Case, async: false

  test "public host helper persists receipts and fences across Mnesia reopen" do
    previous = Application.get_env(:mnesia, :dir)
    dir = Path.join(System.tmp_dir!(), "loom-sdk-effects-#{System.unique_integer([:positive])}")
    Application.put_env(:mnesia, :dir, String.to_charlist(dir))

    try do
      :ok = :mnesia.create_schema([node()])
      {:ok, _} = Application.ensure_all_started(:mnesia)
      {:ok, handle} = Loom.Effects.open(:sdk_host_effects, 2)

      {:atomic, :ok} =
        :mnesia.create_table(:sdk_host_values, attributes: [:key, :value], disc_copies: [node()])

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
               Loom.Effects.complete(handle, envelope, fn ->
                 :mnesia.write({:sdk_host_values, :draft, "saved"})
                 %{"saved" => true}
               end)

      assert receipt.outcome == :completed
      :ok = Application.stop(:mnesia)
      {:ok, _} = Application.ensure_all_started(:mnesia)
      assert {:ok, ^handle} = Loom.Effects.open(:sdk_host_effects, 2)
      :ok = :mnesia.wait_for_tables([:sdk_host_values], 10_000)
      assert {:ok, ^receipt} = Loom.Effects.inspect(handle, envelope)

      assert {:ok, ^receipt} =
               Loom.Effects.complete(handle, envelope, fn -> flunk("replayed mutation") end)

      assert {:ok, ^receipt} = Loom.Effects.cancel(handle, envelope)

      assert {:atomic, [{:sdk_host_values, :draft, "saved"}]} =
               :mnesia.sync_transaction(fn -> :mnesia.read(:sdk_host_values, :draft) end)

      pending = %{envelope | operation_id: "second", deadline_unix_ms: 1}
      assert {:error, :not_found} = Loom.Effects.cancel(handle, pending)
      assert {:ok, fence = %{outcome: :cancelled}} = Loom.Effects.fence(handle, pending)
      :ok = Application.stop(:mnesia)
      {:ok, _} = Application.ensure_all_started(:mnesia)
      assert {:ok, ^handle} = Loom.Effects.open(:sdk_host_effects, 2)
      assert {:ok, ^fence} = Loom.Effects.fence(handle, pending)
      assert {:ok, ^fence} = Loom.Effects.accept(handle, pending)

      assert {:ok, %{outcome: :cancelled}} =
               Loom.Effects.complete(handle, pending, fn -> flunk("unfenced mutation") end)

      assert {:error, :capacity_exhausted} =
               Loom.Effects.accept(handle, %{envelope | operation_id: "third"})

      assert {:error, :capacity_exhausted} =
               Loom.Effects.fence(handle, %{envelope | operation_id: "third"})
    after
      Application.stop(:mnesia)

      if previous,
        do: Application.put_env(:mnesia, :dir, previous),
        else: Application.delete_env(:mnesia, :dir)

      File.rm_rf!(dir)
    end
  end
end
