# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.HA do
  @moduledoc """
  Opt-in active/standby supervision of a PostgreSQL service host.

  Pass the same options as `Loom.Server.Host`, plus optional `:ha` timing options.
  Candidates share a persistent instance ID, registry and authority configuration.
  Each has its own listener address and trusted local instance/pool name. Only a
  native lock owner opens HTTP; route using `/health/ready`. Use independent remote
  workers and `remote: %{recovery: :reattach}`. This does not manage database HA.

  `retry_ms` (default 1000) and `startup_timeout_ms` (default 30000) bound local
  retries. Jitter avoids synchronized contenders. A lock retained by PostgreSQL
  cannot be stolen or expired by this wrapper. `status/1` is a local host diagnostic.
  """
  use GenServer

  def start_link(options), do: GenServer.start_link(__MODULE__, options)

  def child_spec(options),
    do: %{
      id: {__MODULE__, Keyword.fetch!(options, :pool_name)},
      start: {__MODULE__, :start_link, [options]},
      restart: :permanent,
      shutdown: 10_000
    }

  def status(candidate), do: GenServer.call(candidate, :status)

  @impl true
  def init(options) do
    Process.flag(:trap_exit, true)
    {timing, host} = Keyword.pop(options, :ha, [])
    {pool, instance, _} = Loom.Server.Host.configuration!(host)
    retry = Keyword.get(timing, :retry_ms, 1000)
    timeout = Keyword.get(timing, :startup_timeout_ms, 30_000)
    true = Keyword.keys(timing) -- [:retry_ms, :startup_timeout_ms] == []
    true = is_integer(retry) and retry in 250..30_000
    true = is_integer(timeout) and timeout in 1000..120_000
    true = get_in(Keyword.fetch!(instance, :remote), [:recovery]) == :reattach

    true =
      Enum.all?(Keyword.fetch!(instance, :operations), fn {_, op} -> op[:dispatch] == :remote end)

    # A candidate must never remove or reuse another host's local pool.
    true = Process.whereis(pool) == nil
    :yes = :global.register_name({__MODULE__, pool}, self())
    send(self(), :attempt)

    {:ok,
     %{
       host_options: host,
       pool: pool,
       retry: retry,
       timeout: timeout,
       runner: nil,
       monitor: nil,
       timer: nil,
       host: nil,
       state: :standby,
       attempts: 0,
       acquisitions: 0,
       last_failure: nil
     }}
  end

  @impl true
  def format_status(status), do: Map.update(status, :state, %{}, &Map.drop(&1, [:host_options]))

  @impl true
  def handle_call(:status, _, s) do
    {:reply, Map.take(s, [:state, :attempts, :acquisitions, :last_failure]), s}
  end

  @impl true
  def handle_info(:attempt, %{runner: nil} = s) do
    parent = self()

    {runner, ref} =
      :erlang.spawn_opt(fn -> candidate(parent, s.host_options) end, [:link, :monitor])

    timer = Process.send_after(self(), {:startup_timeout, runner}, s.timeout)

    {:noreply,
     %{s | runner: runner, monitor: ref, timer: timer, state: :starting, attempts: s.attempts + 1}}
  end

  def handle_info({:acquired, runner, host}, %{runner: runner} = s) do
    Process.cancel_timer(s.timer)

    {:noreply,
     %{
       s
       | state: :active,
         host: host,
         timer: nil,
         acquisitions: s.acquisitions + 1,
         last_failure: nil
     }}
  end

  def handle_info({:unavailable, runner, reason}, %{runner: runner} = s) do
    {:noreply, %{s | last_failure: reason}}
  end

  def handle_info({:startup_timeout, runner}, %{runner: runner, state: :starting} = s) do
    Process.exit(runner, :kill)
    {:noreply, %{s | last_failure: :startup_timeout}}
  end

  def handle_info({:DOWN, ref, :process, runner, _}, %{monitor: ref, runner: runner} = s) do
    if s.timer, do: Process.cancel_timer(s.timer)
    Process.send_after(self(), :attempt, s.retry + :rand.uniform(max(div(s.retry, 4), 1)))
    reason = if s.state == :active, do: :runtime_lost, else: s.last_failure

    {:noreply,
     %{
       s
       | state: :standby,
         runner: nil,
         monitor: nil,
         host: nil,
         timer: nil,
         last_failure: reason
     }}
  end

  def handle_info(_, s), do: {:noreply, s}

  @impl true
  def terminate(_, s) do
    if s.runner, do: Process.exit(s.runner, :kill)
    :ok
  end

  defp candidate(parent, options) do
    Process.flag(:trap_exit, true)
    runner = self()
    # Parent death must interrupt startup even while it is blocked in database IO.
    spawn(fn ->
      parent_ref = Process.monitor(parent)
      runner_ref = Process.monitor(runner)

      receive do
        {:DOWN, ^parent_ref, :process, _, _} -> Process.exit(runner, :kill)
        {:DOWN, ^runner_ref, :process, _, _} -> :ok
      end
    end)

    id = options |> Keyword.fetch!(:instance) |> Keyword.fetch!(:id)

    case Loom.Postgres.owner_available?(Keyword.fetch!(options, :postgres), id) do
      {:ok, false} ->
        send(parent, {:unavailable, self(), :instance_owned})

      {:ok, true} ->
        case Loom.Server.Host.start_link(options) do
          {:ok, host} ->
            send(parent, {:acquired, self(), host})

            receive do
              {:EXIT, ^host, _} -> :ok
              {:EXIT, ^parent, _} -> Supervisor.stop(host, :shutdown, 5000)
            end

          {:error, reason} ->
            send(parent, {:unavailable, self(), failure(reason)})
        end

      _ ->
        send(parent, {:unavailable, self(), :postgres_unavailable})
    end
  end

  defp failure({:shutdown, {:failed_to_start_child, _, reason}}), do: failure(reason)
  defp failure({:error, reason}), do: failure(reason)
  defp failure({:already_started, _}), do: :local_name_owned

  defp failure(reason)
       when reason in [
              :instance_owned,
              :pool_unavailable,
              :postgres_unavailable,
              :instance_not_ready
            ],
       do: reason

  defp failure(_), do: :host_unavailable
end
