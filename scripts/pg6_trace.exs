# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

# Fixture-local tracing; never enabled by an application or production config.
defmodule PG6.Trace do
  def start(table) do
    tracer = spawn_link(fn -> loop(table, %{}) end)
    :erlang.trace_pattern({:pooler, :take_member, 2}, [{:_, [], [{:return_trace}]}], [:local])

    :erlang.trace_pattern(
      {:loom_pg_tx, :attempt, 6},
      [{[:_, :_, :_, :_, :"$1", :_], [{:<, :"$1", 3}], []}],
      [:local]
    )

    :erlang.trace(:all, true, [:call, :arity, :monotonic_timestamp, {:tracer, tracer}])
    tracer
  end

  def stop(tracer) do
    :erlang.trace(:all, false, [:call, :arity, :monotonic_timestamp])
    :erlang.trace_pattern({:pooler, :take_member, 2}, false, [:local])
    :erlang.trace_pattern({:loom_pg_tx, :attempt, 6}, false, [:local])
    # A trace delivery barrier prevents the report racing outstanding samples.
    ref = :erlang.trace_delivered(:all)
    receive do: ({:trace_delivered, :all, ^ref} -> :ok)
    send(tracer, {:finish, self()})
    receive do: ({:trace_finished, ^tracer} -> :ok)
  end

  defp loop(table, pending) do
    receive do
      {:trace_ts, pid, :call, {:pooler, :take_member, 2}, at} ->
        loop(table, Map.put(pending, pid, at))

      {:trace_ts, pid, :return_from, {:pooler, :take_member, 2}, _result, at} ->
        {started, rest} = Map.pop(pending, pid)

        if started do
          ms = System.convert_time_unit(at - started, :native, :microsecond) / 1000
          :ets.insert(table, {{:checkout, System.unique_integer([:positive])}, ms})
        end

        loop(table, rest)

      {:trace_ts, _, :call, {:loom_pg_tx, :attempt, 6}, _} ->
        :ets.insert(table, {{:retry, System.unique_integer([:positive])}, 1})
        loop(table, pending)

      {:finish, caller} ->
        send(caller, {:trace_finished, self()})
    end
  end
end
