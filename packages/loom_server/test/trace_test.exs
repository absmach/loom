# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.TraceTest do
  use ExUnit.Case, async: false

  defmodule UnavailableExporter do
    def init(owner), do: {:ok, owner}
    def shutdown(_), do: :ok

    def export(_, _, owner) do
      send(owner, :export_attempted)
      Process.sleep(5_000)
      :error
    end
  end

  setup do
    on_exit(fn ->
      Application.stop(:opentelemetry)
      Application.delete_env(:opentelemetry, :processors)
    end)

    :ok
  end

  test "disabled tracing, malformed headers and unsampled parents preserve the application result" do
    Application.put_env(:opentelemetry, :processors, [
      {:otel_batch_processor,
       %{exporter: {:otel_exporter_pid, self()}, scheduled_delay_ms: 10, max_queue_size: 32}}
    ])

    {:ok, _} = Application.ensure_all_started(:opentelemetry)

    for parent <- [
          nil,
          "bad",
          "00-00000000000000000000000000000000-1111111111111111-01",
          String.duplicate("x", 4096)
        ] do
      refute :loom_trace.valid(parent)
      assert :value == :loom_trace.span(false, parent, "disabled", :parent, fn -> :value end)
      assert :value == :loom_trace.span(true, parent, "malformed", :parent, fn -> :value end)
    end

    parent = "00-11111111111111111111111111111111-2222222222222222-00"
    assert :loom_trace.valid(parent)

    assert :value ==
             :loom_trace.span(true, parent, "unsampled", :parent, fn ->
               assert String.ends_with?(:loom_trace.capture(), "-00")
               :value
             end)

    assert :undefined == :loom_trace.capture()
  end

  test "slow failed exporter cannot block or repeat operations and its timeout drains batches" do
    Application.put_env(:opentelemetry, :processors, [
      {:otel_batch_processor,
       %{
         exporter: {UnavailableExporter, self()},
         scheduled_delay_ms: 10,
         max_queue_size: 32,
         check_table_size_ms: 10,
         exporting_timeout_ms: 50
       }}
    ])

    {:ok, _} = Application.ensure_all_started(:opentelemetry)
    count = :counters.new(1, [])

    run = fn enabled ->
      {micros, :ok} =
        :timer.tc(fn ->
          for _ <- 1..2_000 do
            :ok =
              :loom_trace.span(enabled, :undefined, "fixture.overhead", :parent, fn ->
                :counters.add(count, 1, 1)
                :ok
              end)
          end

          :ok
        end)

      micros
    end

    disabled = run.(false)
    enabled = run.(true)
    assert :counters.get(count, 1) == 4_000
    assert_receive :export_attempted, 1000
    # An operation takes no dependency on the exporter's five-second sleep.
    assert enabled < 2_000_000

    assert_raise RuntimeError, "one failure", fn ->
      :loom_trace.span(true, :undefined, "fixture.failure", :parent, fn ->
        :counters.add(count, 1, 1)
        raise "one failure"
      end)
    end

    assert :counters.get(count, 1) == 4_001
    Process.sleep(150)
    IO.puts("trace overhead fixture: disabled=#{disabled}us enabled=#{enabled}us spans=2000")
    assert :undefined == :loom_trace.capture()
  end
end
