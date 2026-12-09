# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule EmbeddedHostTest do
  use ExUnit.Case

  test "a real consumer runs two scoped instances and catches up through the SDK" do
    assert EmbeddedHost.run() == :ok

    if EmbeddedHost.Storage.postgres?() do
      assert {:postgres, _} = EmbeddedHost.Storage.backend()
      refute :mnesia in Enum.map(Application.started_applications(), &elem(&1, 0))
    end

    for application <- [:loom, :loom_runtime, :loom_adapters, :loom_tui, :loom_cli] do
      assert Application.spec(application) == nil
    end

    assert :code.which(:loom_runtime_local) == :non_existing
    assert :code.which(:loom_adapter_claude) == :non_existing
    assert :code.which(:loom_notification_adapter_log) != :non_existing
  end
end
