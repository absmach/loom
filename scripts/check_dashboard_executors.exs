# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

# From packages/loom_dashboard: MIX_ENV=test mix run ../../scripts/check_dashboard_executors.exs
# Cached synthetic host snapshots; no sockets, external probes or providers.
defmodule Loom.Dashboard.ExecutorCheck do
  import Phoenix.LiveViewTest
  @behaviour Loom.ExecutorInventory
  def authorize(:observe_executor, _, %{executor_id: id}, _),
    do: if(String.ends_with?(id, "7"), do: :deny, else: :allow)

  def authorize(_, _, _, _), do: :allow

  def snapshot(_, %{table: table}) do
    [{:snapshot, data}] = :ets.lookup(table, :snapshot)
    {:ok, data}
  end

  def run do
    table = :ets.new(:executor_measurement, [:public, :set])

    {:ok, instance} =
      Loom.start_link(
        id: "executor-benchmark",
        storage: :ets,
        authorization: %{module: __MODULE__, options: %{}},
        executor_inventory: %{module: __MODULE__, options: %{table: table}}
      )

    Process.unlink(instance)

    context = %{
      schema_version: 1,
      scope: %{application: "bench", tenant: "visible", resource: "fleet"},
      actor: %{id: "viewer", authority_ref: "fixture"}
    }

    try do
      samples =
        for count <- [1, 32, 128] do
          now = System.system_time(:millisecond)

          rows =
            for n <- 1..count do
              %{
                executor_id: "worker-#{n}",
                name: "Worker #{n}",
                scope: %{
                  context.scope
                  | tenant: if(rem(n, 10) == 0, do: "other", else: "visible")
                },
                observed_at_unix_ms: if(rem(n, 3) == 0, do: now - 60_000, else: now),
                health: :healthy,
                active: 1,
                max_concurrency: 4
              }
            end

          :ets.insert(
            table,
            {:snapshot, %{schema_version: 1, observed_at_unix_ms: now, executors: rows}}
          )

          {:ok, inventory} = Loom.executors(instance, context)

          expected =
            Enum.count(
              rows,
              &(&1.scope == context.scope and
                  authorize(:observe_executor, context, &1, %{}) == :allow)
            )

          ^expected = length(inventory.executors)

          true =
            Enum.all?(inventory.executors, fn row ->
              row.freshness == :fresh or (row.health == :unknown and row.active == :null)
            end)

          html = render_component(&Loom.Dashboard.Components.executors/1, inventory: inventory)

          %{
            reported_rows: count,
            visible_rows: expected,
            query: timing(fn -> Loom.executors(instance, context) end),
            render:
              timing(fn ->
                render_component(&Loom.Dashboard.Components.executors/1, inventory: inventory)
              end),
            response_bytes: byte_size(Jason.encode!(inventory)),
            html_bytes: byte_size(html)
          }
        end

      IO.puts(Jason.encode!(%{result: "passed", iterations: 20, samples: samples}, pretty: true))
    after
      GenServer.stop(instance, :shutdown, 10_000)
      :ets.delete(table)
    end
  end

  defp timing(fun) do
    fun.()

    values =
      for _ <- 1..20 do
        :erlang.garbage_collect()
        {us, _} = :timer.tc(fun)
        us
      end
      |> Enum.sort()

    %{p50_us: Enum.at(values, 9), p95_us: Enum.at(values, 18), max_us: List.last(values)}
  end
end

Loom.Dashboard.ExecutorCheck.run()
