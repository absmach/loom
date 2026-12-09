# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.StorageContractTest do
  use ExUnit.Case, async: true

  test "durable storage is explicit and removed legacy selections fail closed" do
    assert {:error, :invalid_instance_options} = Loom.start_link(id: "missing-storage")
    assert {:error, :invalid_instance_options} = Loom.start_link(id: "legacy", storage: :mnesia)
    assert {:error, :explicit_storage_required} = :loom_store.open("missing-storage")
    assert {:error, :invalid_storage_mode} = :loom_store.open("legacy", :mnesia)
    assert {:error, :invalid_options} = Loom.Effects.open(:old_receipt_table)
    assert {:error, :invalid_options} = Loom.Outbox.open(:old_outbox_table)
  end
end
