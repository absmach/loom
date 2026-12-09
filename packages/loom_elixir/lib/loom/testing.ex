# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Testing do
  @moduledoc """
  Bounded polling helpers for host integration tests. No authorization is installed
  by these helpers; tests supply their own explicit policy and operation registry.
  """

  @doc "Loads the shared deterministic draft/review/gate definition. It grants no authority."
  def fixture do
    path =
      :filename.join([:code.priv_dir(:loom_elixir), ~c"fixtures", ~c"embedded_workflow.term"])

    {:ok, [definition]} = :file.consult(path)
    definition
  end

  @doc """
  Injects a fault into an instance started with `fault_injection: true` (the
  failure test kit). The engine then behaves as if the failure happened at that
  exact point, for embedded operations and remote workers in every SDK alike.
  Each fault fires `times:` times (default 1), on attempt `attempt:` (default 1)
  of a step, optionally only in `workflow_id:` or `step:`.

    * `%{kind: :crash, key: key, at: :before_call | :after_call | :after_commit}`
      kills the attempt at journaled call `key`: before its effect runs; after
      the effect ran but before its result is recorded (the classic "worker died
      after charging"); or after the result was recorded but before the worker
      heard back. An embedded attempt's process exits; a remote attempt loses its
      lease and its worker is told `lease_expired`.
    * `%{kind: :outcome, step: id, outcome: :uncertain | :failed}` replaces what
      the attempt reported: `:uncertain` as if the result was lost after the work
      happened, `:failed` as a retryable failure (`"reason" => "fault_injected"`).
    * `%{kind: :lose_lease, step: id}`: a remote attempt's lease expires as soon
      as its worker starts it, so the worker runs on as a zombie whose later calls
      are refused while the step recovers.
    * `%{kind: :partition, duration_ms: ms}`: every remote worker request fails
      with `unavailable` for `ms` of the Loom clock (use `Loom.Clock.virtual/0`
      to control it).

  Returns `{:ok, %{fault_id: id}}`, or `{:error, %{code: :fault_injection_disabled}}`
  on an instance without the option.
  """
  def inject_fault(instance, fault) when is_map(fault),
    do: :loom_fault.inject(instance, fault)

  @doc """
  Replays a recorded step of a real run against an operation's code as it is
  now, with no effects: a check to run before deploying a change to a journaled
  operation. `module.execute(envelope, options)` runs with the recorded
  attempt's envelope, and every journal request it makes (`Loom.Journal.step/6`,
  sleeps, waits, asks, spawns, patch markers) is answered from what the run
  recorded, normalized and digested as a real attempt's would be. Nothing runs
  for real and nothing is written.

  It stops at the first divergence (a call whose key, kind, effect or input
  differs, or one the recording lacks while recorded calls remain ahead) or
  where the recording ends (a call not made yet, or a pause still waiting). A
  call the recording lacks is a divergence when the step finished, since its
  journal is complete; so is a recorded call the code never asked for.

  Returns `{:ok, report}` with `status` (`:ok`, `:diverged` or `:crashed`),
  `divergences` (each `%{key, reason, recorded}`, reason `:input_changed`,
  `:kind_changed`, `:effect_changed`, `:not_recorded` or `:not_requested`),
  `completed` (the code returned, or continued as a new run: then `result` is
  `%{"continued_as" => workflow_id}`, the step's recorded output), `stopped_at`
  (the key where the recording ended), `requested` keys, the code's `result`
  and the step's recorded `step_status`. Needs read access to the run.
  """
  def replay(instance, context, workflow_id, step_id, module, options \\ %{}) do
    with {:ok, bundle} <- Loom.replay_step(instance, context, workflow_id, step_id) do
      ask = fn body -> Loom.replay_check(instance, context, workflow_id, step_id, body) end
      # The keys asked so far. Calls made in parallel (`Loom.Journal.parallel/4`,
      # `map/5`) ask from their own processes, one at a time.
      {:ok, asked} = Agent.start_link(fn -> [] end)

      journal = fn
        %{action: :begin_entry} = request ->
          reply =
            Agent.get_and_update(asked, fn requested ->
              case ask.(%{request: Map.delete(request, :action), requested: requested}) do
                {:ok, %{state: :stop}} = stop -> {stop, requested}
                {:ok, _} = ok -> {ok, requested ++ [request.key]}
                error -> {error, requested}
              end
            end)

          case reply do
            {:ok, %{state: :stop} = stop} ->
              throw({:loom_replay_stop, stop})

            {:ok, _} ->
              reply

            # A child the step may not start, refused as a real attempt would be.
            {:error, %{code: code}}
            when code in [:spawn_not_declared, :spawn_limit_reached, :child_depth_exceeded] ->
              reply

            {:error, error} ->
              raise "replay check refused #{inspect(request.key)}: #{inspect(error)}"
          end

        _ ->
          throw(
            {:loom_replay_stop,
             %{
               state: :stop,
               reason: :diverged,
               divergence: %{key: nil, reason: :unexpected_commit, recorded: %{}}
             }}
          )
      end

      outcome =
        try do
          {:returned,
           module.execute(bundle.envelope, Map.put(Map.new(options), :loom_journal, journal))}
        catch
          :throw, {:loom_replay_stop, reply} -> {:stopped, reply}
          # The step completes as the run continues, with this output.
          :throw, {:loom_journal_continue, next} -> {:returned, %{"continued_as" => next}}
          kind, reason -> {:crashed, Exception.format(kind, reason, __STACKTRACE__)}
        end

      requested = Agent.get(asked, & &1)
      Agent.stop(asked)

      base = %{
        requested: requested,
        step_status: bundle.step_status,
        completed: false,
        stopped_at: nil,
        result: nil
      }

      report =
        case outcome do
          {:returned, result} ->
            {:ok, done} = ask.(%{done: true, requested: requested})

            Map.merge(base, %{
              status: done.status,
              divergences: done.divergences,
              completed: true,
              result: result
            })

          {:stopped, %{reason: :frontier, key: key}} ->
            Map.merge(base, %{status: :ok, divergences: [], stopped_at: key})

          {:stopped, %{divergence: divergence}} ->
            Map.merge(base, %{
              status: :diverged,
              divergences: [divergence],
              stopped_at: divergence.key
            })

          {:crashed, error} ->
            Map.merge(base, %{status: :crashed, divergences: [], result: error})
        end

      {:ok, report}
    end
  end

  @doc "The instance's injected faults, each with how often it `fired`."
  def faults(instance) do
    {:ok, faults} = :loom_fault.list(instance)
    faults
  end

  @doc "Removes every fault injected into the instance."
  def clear_faults(instance), do: :loom_fault.clear(instance)

  def await_status(instance, context, workflow_id, expected, options \\ []) do
    timeout = Keyword.get(options, :timeout, 5_000)
    interval = Keyword.get(options, :interval, 10)

    if not (is_integer(timeout) and timeout >= 0 and is_integer(interval) and interval > 0),
      do: raise(ArgumentError, "timeout must be nonnegative and interval must be positive")

    deadline = System.monotonic_time(:millisecond) + timeout
    await(instance, context, workflow_id, expected, deadline, interval)
  end

  defp await(instance, context, id, expected, deadline, interval) do
    case Loom.get(instance, context, id) do
      {:ok, %{status: ^expected} = snapshot} ->
        {:ok, snapshot}

      {:error, _} = error ->
        error

      {:ok, snapshot} ->
        remaining = deadline - System.monotonic_time(:millisecond)

        if remaining <= 0 do
          {:error, %{schema_version: 1, code: :await_timeout, last_status: snapshot.status}}
        else
          Process.sleep(min(interval, remaining))
          await(instance, context, id, expected, deadline, interval)
        end
    end
  end
end
