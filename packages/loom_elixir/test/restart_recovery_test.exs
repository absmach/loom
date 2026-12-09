# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomRestartRecoveryTest do
  # Restart recovery: a run active when its instance stopped resumes on its own
  # when every in-flight attempt is safe to watch again or to replace, and is
  # suspended for a person otherwise. Needs durable storage (PostgreSQL).
  use ExUnit.Case, async: false
  @moduletag :postgres
  require Record

  Record.defrecordp(
    :execution,
    Record.extract(:execution, from: "../../apps/loom_store/include/loom_store.hrl")
  )

  Record.defrecordp(
    :task,
    Record.extract(:task, from: "../../apps/loom_store/include/loom_store.hrl")
  )

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  # Charges through the journal, then hangs on the first attempt: the instance
  # stops with the charge open. A later attempt completes.
  defmodule Pay do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner} = options) do
      pay = fn %{idempotency_key: key} ->
        send(owner, {:charged, key, envelope.generation})
        if envelope.generation == 1, do: Process.sleep(:infinity)
        {:ok, %{"charge_id" => "ch_1"}}
      end

      {:ok, charge} =
        Loom.Journal.step(options, "charge", :idempotent_mutation, %{"amount" => 5}, pay)

      Loom.Operation.result(envelope, :completed, charge, receipt_ref: "r")
    end
  end

  # Not journaled: nothing records what happened before the instance stopped.
  defmodule Ship do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner}) do
      send(owner, {:shipping, envelope.generation})
      if envelope.generation == 1, do: Process.sleep(:infinity)
      Loom.Operation.result(envelope, :completed, %{"shipped" => true}, receipt_ref: "r")
    end
  end

  # Hangs on its first invocation only, whatever the attempt number.
  defmodule Hold do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner, once: once}) do
      send(owner, {:holding, envelope.attempt_id})
      if :ets.insert_new(once, {:hung}), do: Process.sleep(:infinity)
      Loom.Operation.result(envelope, :completed, %{"held" => true}, receipt_ref: "r")
    end
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "restart"},
    actor: %{id: "user", authority_ref: "grant"}
  }

  @limits %{
    max_steps: 4,
    max_attempts: 3,
    max_duration_ms: 600_000,
    max_output_bytes: 4096,
    max_cost_microunits: 0
  }

  setup do
    options = %{owner: self(), once: :ets.new(:once, [:public, :set])}

    spec = [
      id: Loom.PostgresTestStorage.id(),
      storage: Loom.PostgresTestStorage.storage(),
      authorization: %{module: Policy, options: %{}},
      operations: %{
        {"pay", "1"} => %{
          module: Pay,
          options: options,
          effect: :idempotent_mutation,
          journaled: true
        },
        {"ship", "1"} => %{module: Ship, options: options, effect: :idempotent_mutation},
        {"hold", "1"} => %{module: Hold, options: options, effect: :idempotent_mutation}
      }
    ]

    %{spec: spec}
  end

  defp start(spec, extra \\ []),
    do: start_supervised!(Supervisor.child_spec({Loom, spec ++ extra}, id: :loom))

  defp restart(spec, extra \\ []) do
    :ok = stop_supervised(:loom)
    start(spec, extra)
  end

  defp submit(i, op, id) do
    definition =
      Loom.Workflow.new("order", definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.operation("step", op, "1")

    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(definition, id, id, %{}))

    run
  end

  defp events(i, run) do
    {:ok, %{events: events}} = Loom.events(i, @context, run)
    Enum.map(events, & &1.type)
  end

  # A release of the host that renamed or removed its modules: the stored runs name
  # modules this VM never had. The instance starts, its history can be read, new work
  # runs, and the run that was active waits for a person.
  test "a host that no longer has the modules of its stored runs still starts", c do
    i = start(c.spec)
    done = submit(i, "hold", "done")
    assert_receive {:holding, _}, 5_000
    :ok = stop_supervised(:loom)

    {:postgres, pool} = c.spec[:storage]
    gone = "Elixir.Gone#{System.unique_integer([:positive])}"

    {:ok, _} =
      :loom_pg_pool.with_connection(pool, fn connection ->
        for table <- ["workflows", "attempts"] do
          {:ok, changed} =
            :epgsql.equery(
              connection,
              "UPDATE loom.#{table} SET payload = convert_to(replace(convert_from(payload, 'UTF8'), " <>
                "'Elixir.LoomRestartRecoveryTest', $2), 'UTF8') WHERE instance_id = $1",
              [c.spec[:id], gone]
            )

          assert changed == 1
        end

        {:ok, :renamed}
      end)

    assert_raise ArgumentError, fn -> String.to_existing_atom(gone <> ".Policy") end
    i = start(c.spec)
    {:ok, run} = Loom.Testing.await_status(i, @context, done, :suspended, timeout: 10_000)
    assert run.continuation.reason == :incompatible_resume_contract
    assert {:ok, %{workflows: [%{workflow_id: ^done}]}} = Loom.list(i, @context)

    new = submit(i, "hold", "new")
    {:ok, _} = Loom.Testing.await_status(i, @context, new, :completed, timeout: 10_000)
  end

  test "a journaled step whose open call is safe to repeat resumes with a new attempt", c do
    i = start(c.spec)
    run = submit(i, "pay", "pay")
    assert_receive {:charged, key, 1}, 5_000

    i = restart(c.spec)
    # The replacement repeats the charge with the same idempotency key.
    assert_receive {:charged, ^key, 2}, 10_000
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)

    assert [%{status: :failed, retry: %{reason: :worker_lost}}, %{status: :completed}] =
             Enum.sort_by(hd(done.steps).attempts, & &1.number)

    assert "workflow_recovered" in events(i, run)
  end

  test "a step that is not journaled still waits for a person", c do
    i = start(c.spec)
    run = submit(i, "ship", "ship")
    assert_receive {:shipping, 1}, 5_000

    i = restart(c.spec)
    {:ok, suspended} = Loom.Testing.await_status(i, @context, run, :suspended, timeout: 10_000)
    assert hd(suspended.steps).status == :uncertain
    refute_receive {:shipping, _}, 300
  end

  test "restart_recovery: :explicit suspends every active run", c do
    i = start(c.spec)
    run = submit(i, "pay", "explicit")
    assert_receive {:charged, _, 1}, 5_000

    i = restart(c.spec, restart_recovery: :explicit)
    {:ok, _} = Loom.Testing.await_status(i, @context, run, :suspended, timeout: 10_000)
    refute_receive {:charged, _, _}, 300
    refute "workflow_recovered" in events(i, run)
  end

  # What a pause that lands as a step is admitted leaves behind: the step is
  # ready and its attempt queued, never invoked. Made here from a hanging
  # attempt, rewritten in the store before the instance stops.
  defp queued_before_stop(i, run) do
    assert_receive {:holding, attempt}, 5_000
    options = :loom_instance.options(i)
    store = :loom_services.store(options)

    task_id =
      :loom_store.transaction(store, fn ->
        {:ok, e} = :loom_store.get(store, :executions, attempt)
        result = Map.delete(execution(e, :result), :intent)
        queued = execution(e, status: :queued, started_at: :undefined, result: result)
        :ok = :loom_store.put(store, :executions, queued)
        {:ok, t} = :loom_store.get(store, :tasks, execution(e, :task_id))
        :ok = :loom_store.put(store, :tasks, task(t, status: :ready))
        execution(e, :task_id)
      end)

    {:ok, p} = :loom_store.get(store, :projects, run)
    statuses = Map.put(:loom_workflow.metadata(p).statuses, task_id, :ready)
    :loom_workflow.save(p, statuses, options, :workflow_updated, %{}, [])
    attempt
  end

  test "a queued attempt never invoked is taken up again after a restart", c do
    i = start(c.spec)
    run = submit(i, "hold", "queued")
    attempt = queued_before_stop(i, run)

    i = restart(c.spec)
    # Nothing was sent, so the run goes on by itself, on the same attempt.
    assert_receive {:holding, ^attempt}, 10_000
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert [%{status: :completed, attempt_id: ^attempt}] = hd(done.steps).attempts
    assert "workflow_recovered" in events(i, run)
  end

  test "a run suspended at restart cancels a queued attempt never invoked", c do
    i = start(c.spec)
    run = submit(i, "hold", "queued-explicit")
    attempt = queued_before_stop(i, run)

    i = restart(c.spec, restart_recovery: :explicit)
    {:ok, suspended} = Loom.Testing.await_status(i, @context, run, :suspended, timeout: 10_000)
    # Not uncertain: there is nothing to reconcile, and the run resumes as is.
    assert [%{status: :cancelled, attempt_id: ^attempt}] = hd(suspended.steps).attempts
    refute_receive {:holding, _}, 300

    {:ok, suspended} = Loom.Testing.await_status(i, @context, run, :suspended)
    {:ok, _} = Loom.resume(i, @context, Loom.Workflow.resumption(suspended, "go-on"))
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)

    assert [%{status: :cancelled}, %{status: :completed}] =
             Enum.sort_by(hd(done.steps).attempts, & &1.number)
  end
end
