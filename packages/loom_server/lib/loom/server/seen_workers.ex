# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.SeenWorkers do
  @moduledoc """
  The workers of a server, as it sees them: who asks for work, for which operations,
  and how many attempts each has in hand (`Loom.ExecutorInventory`).

  Every worker says its name (`worker_instance`), operations, labels and build when it
  asks for work, so nothing has to be configured or reported. Workers that use the same
  name are shown as one. This is kept in memory only: after a restart, a worker is here
  again with its next request.

  Start it with `instance`, and with `context`, a context that may read the instance's
  runs: the worker of an attempt that was claimed before a restart is read from its run.
  """
  use GenServer
  @behaviour Loom.ExecutorInventory

  # A waiting request takes up to 25 s, and a busy worker renews its lease more often.
  @fresh_ms 60_000
  # A worker that went away is shown as such for a while.
  @keep_ms 600_000
  @max_rows 4096
  # A report holds at most 128 workers and 64 KiB.
  @workers 128
  @bytes 60_000

  def start_link(options), do: GenServer.start_link(__MODULE__, options)

  @doc "The `executor_inventory` of an instance whose workers are seen here."
  def inventory(instance),
    do: %{module: __MODULE__, options: %{instance: instance}, stale_after_ms: @fresh_ms}

  @doc "Takes note of a worker's request that was answered with `{:ok, _}`."
  def note(instance, context, action, body, {:ok, _}) do
    with {table, reader} <- table(instance), do: seen(table, reader, context, action, body)
    :ok
  rescue
    # The table went with its owner, which is being started again.
    ArgumentError -> :ok
  end

  def note(_, _, _, _, _), do: :ok

  defp seen(table, _, context, "discover", body) do
    put(table, {:worker, context.scope, name(context, body)}, %{
      seen: now(),
      operations:
        for(%{"operation" => n, "version" => v} <- body["operations"], do: %{name: n, version: v}),
      capabilities:
        for({k, v} <- Enum.sort(body["labels"] || %{}), do: "#{k}=#{v}") ++
          if(build = body["build_id"], do: ["build #{build}"], else: [])
    })
  end

  defp seen(table, _, context, "claim", %{"attempt_id" => id} = body) do
    put(table, {:attempt, id}, %{seen: now(), worker: {context.scope, name(context, body)}})
    touch(table, {:worker, context.scope, name(context, body)})
  end

  defp seen(table, reader, context, action, %{"attempt_id" => id} = body) do
    case :ets.lookup(table, {:attempt, id}) do
      [{_, %{worker: {scope, name}} = attempt}] ->
        if action == "complete",
          do: :ets.delete(table, {:attempt, id}),
          else: put(table, {:attempt, id}, %{attempt | seen: now()})

        touch(table, {:worker, scope, name})

      [] when action != "complete" ->
        with name when is_binary(name) <- claimed_by(reader, context, body) do
          put(table, {:attempt, id}, %{seen: now(), worker: {context.scope, name}})
          touch(table, {:worker, context.scope, name})
        end

      [] ->
        :ok
    end
  end

  defp seen(_, _, _, _, _), do: :ok

  defp name(context, body), do: body["worker_instance"] || context.actor.id

  # Claimed before this server started.
  defp claimed_by({instance, reader}, context, %{"workflow_id" => run, "attempt_id" => id}) do
    with {:ok, run} <- Loom.get(instance, %{reader | scope: context.scope}, run) do
      Enum.find_value(run.steps, fn step ->
        Enum.find_value(
          step.attempts,
          &(&1.attempt_id == id && (text(&1.remote_worker.worker_instance) || context.actor.id))
        )
      end)
    end
  end

  defp claimed_by(_, _, _), do: nil

  defp text(value), do: if(is_binary(value), do: value)

  defp touch(table, key) do
    known =
      case :ets.lookup(table, key) do
        [{_, worker}] -> worker
        [] -> %{operations: [], capabilities: []}
      end

    put(table, key, Map.put(known, :seen, now()))
  end

  defp put(table, key, value) do
    if :ets.info(table, :size) < @max_rows or :ets.member(table, key),
      do: :ets.insert(table, {key, value})
  end

  @impl Loom.ExecutorInventory
  def snapshot(%{scope: scope}, %{instance: instance}) do
    case table(instance) do
      {table, _} ->
        active =
          :ets.select(table, [
            {{{:attempt, :_}, %{worker: {scope, :"$1"}, seen: :"$2"}},
             [{:>, :"$2", now() - @fresh_ms}], [:"$1"]}
          ])
          |> Enum.frequencies()

        rows =
          :ets.select(table, [{{{:worker, scope, :"$1"}, :"$2"}, [], [{{:"$1", :"$2"}}]}])
          |> Enum.sort_by(fn {_, worker} -> -worker.seen end)
          |> Enum.take(@workers)
          |> Enum.map(fn {name, worker} ->
            %{
              executor_id: name,
              name: name,
              scope: scope,
              health: :healthy,
              connectivity: :connected,
              observed_at_unix_ms: worker.seen,
              eligible_operations: worker.operations,
              capabilities: Enum.take(worker.capabilities, 32),
              active: Map.get(active, name, 0)
            }
          end)

        {:ok, %{schema_version: 1, observed_at_unix_ms: now(), executors: fit(rows)}}

      nil ->
        {:error, :unavailable}
    end
  end

  # With more than fit, those seen last.
  defp fit(rows) do
    {rows, _} =
      Enum.reduce_while(rows, {[], 0}, fn row, {kept, size} ->
        size = size + byte_size(Jason.encode!(row)) + 1
        if size > @bytes, do: {:halt, {kept, size}}, else: {:cont, {[row | kept], size}}
      end)

    rows
  end

  defp table(instance), do: :persistent_term.get({__MODULE__, instance}, nil)
  defp now, do: System.os_time(:millisecond)

  @impl GenServer
  def init(options) do
    Process.flag(:trap_exit, true)
    instance = Keyword.fetch!(options, :instance)
    table = :ets.new(__MODULE__, [:public, :set, read_concurrency: true])

    :persistent_term.put(
      {__MODULE__, instance},
      {table, {instance, Keyword.fetch!(options, :context)}}
    )

    {:ok, %{instance: instance, table: table}, {:continue, :tick}}
  end

  @impl GenServer
  def handle_continue(:tick, state) do
    Process.send_after(self(), :forget, 30_000)
    {:noreply, state}
  end

  @impl GenServer
  def handle_info(:forget, %{table: table} = state) do
    forget(table, {:attempt, :_}, @keep_ms)
    forget(table, {:worker, :_, :_}, @keep_ms)
    {:noreply, state, {:continue, :tick}}
  end

  def handle_info(_, state), do: {:noreply, state}

  defp forget(table, key, age),
    do: :ets.select_delete(table, [{{key, %{seen: :"$1"}}, [{:<, :"$1", now() - age}], [true]}])

  @impl GenServer
  def terminate(_, state), do: :persistent_term.erase({__MODULE__, state.instance})
end
