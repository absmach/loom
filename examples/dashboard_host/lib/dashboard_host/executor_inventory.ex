# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHost.ExecutorInventory do
  @moduledoc "Deterministic observation examples; these are not real remote workers."
  @behaviour Loom.ExecutorInventory

  @impl true
  def snapshot(_context, _) do
    now = System.os_time(:millisecond)
    scope = DashboardHost.Demo.context().scope

    row = %{
      executor_id: "demo-healthy",
      name: "Demo executor · healthy",
      scope: scope,
      health: :healthy,
      observed_at_unix_ms: now,
      connectivity: :connected,
      eligible_operations: [
        %{name: "fixture.draft", version: "1"},
        %{name: "fixture.review", version: "1"}
      ],
      capabilities: ["synthetic demo worker"],
      active: 1,
      max_concurrency: 4
    }

    rows = [
      row,
      %{
        row
        | executor_id: "demo-degraded",
          name: "Demo executor · degraded",
          health: :degraded,
          active: 4
      },
      %{
        row
        | executor_id: "demo-stale",
          name: "Demo executor · stale report",
          observed_at_unix_ms: now - 60_000
      },
      %{row | executor_id: "demo-unknown", name: "Demo executor · no heartbeat", health: :unknown}
      |> Map.drop([:observed_at_unix_ms, :active, :max_concurrency])
    ]

    {:ok, %{schema_version: 1, observed_at_unix_ms: now, executors: rows}}
  end
end
