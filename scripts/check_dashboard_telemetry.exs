# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

# Ephemeral ETS microbenchmark only. Durable workloads: scripts/check_postgres_load.py.
# From packages/loom_dashboard: MIX_ENV=test mix run ../../scripts/check_dashboard_telemetry.exs
# Empty-store API calls; no operations, providers, persistent preview data or exporters.
defmodule Loom.Dashboard.TelemetryCheck do
  import Phoenix.LiveViewTest
  def authorize(_, _, _, _), do: :allow

  def run do
    root = Path.join(System.tmp_dir!(), "loom-telemetry-#{System.system_time(:nanosecond)}")
    File.mkdir!(root)

    try do
      samples =
        for backend <- [:ets], enabled <- [false, true], do: sample(backend, enabled)

      IO.puts(
        Jason.encode!(%{result: "passed", iterations: 1000, samples: samples}, pretty: true)
      )
    after
      File.rm_rf!(root)
    end
  end

  defp sample(backend, enabled) do
    {:ok, instance} =
      Loom.start_link(
        id: "telemetry-bench-#{backend}-#{enabled}",
        storage: backend,
        telemetry: enabled,
        authorization: %{module: __MODULE__, options: %{}}
      )

    Process.unlink(instance)

    context = %{
      schema_version: 1,
      scope: %{application: "bench", tenant: "visible", resource: "runs"},
      actor: %{id: "operator", authority_ref: "fixture"}
    }

    try do
      query = fn -> {:ok, %{workflows: []}} = Loom.list(instance, context) end
      query.()
      serial = timing(query, 1000)
      {:ok, before} = Loom.telemetry(instance, context)
      if enabled, do: 1001 = Enum.find(before.series, &(&1.operation == :list)).count
      memory_before = memory(instance, enabled)

      {parallel_us, results} =
        :timer.tc(fn ->
          1..16
          |> Task.async_stream(fn _ -> Enum.each(1..500, fn _ -> query.() end) end,
            max_concurrency: 16,
            timeout: 30_000
          )
          |> Enum.to_list()
        end)

      true = Enum.all?(results, &(&1 == {:ok, :ok}))
      {:ok, after_calls} = Loom.telemetry(instance, context)
      if enabled, do: 9001 = Enum.find(after_calls.series, &(&1.operation == :list)).count

      if enabled do
        {:ok, export} = Loom.Telemetry.prometheus(instance, context)
        File.write!("/tmp/loom-d4-telemetry.prom", export)
      end

      %{
        backend: backend,
        enabled: enabled,
        serial_query: serial,
        concurrent_calls: 8000,
        concurrent_viewers: 16,
        concurrent_elapsed_us: parallel_us,
        read: timing(fn -> Loom.telemetry(instance, context) end, 1000),
        render:
          timing(
            fn ->
              render_component(&Loom.Dashboard.Components.api_telemetry/1, telemetry: after_calls)
            end,
            100
          ),
        export:
          if(enabled,
            do: timing(fn -> Loom.Telemetry.prometheus(instance, context) end, 100),
            else: nil
          ),
        response_bytes: byte_size(Jason.encode!(after_calls)),
        telemetry_table_bytes_before: memory_before,
        telemetry_table_bytes_after: memory(instance, enabled),
        series: length(after_calls.series)
      }
    after
      GenServer.stop(instance, :shutdown, 10_000)
    end
  end

  defp memory(_, false), do: 0

  defp memory(instance, true) do
    table = :loom_instance.options(instance).telemetry.table
    18 = :ets.info(table, :size)
    :ets.info(table, :memory) * :erlang.system_info(:wordsize)
  end

  defp timing(fun, count) do
    samples =
      for _ <- 1..count do
        {us, _} = :timer.tc(fun)
        us
      end
      |> Enum.sort()

    %{
      p50_us: Enum.at(samples, div(count, 2) - 1),
      p95_us: Enum.at(samples, ceil(count * 0.95) - 1),
      max_us: List.last(samples)
    }
  end
end

Loom.Dashboard.TelemetryCheck.run()
