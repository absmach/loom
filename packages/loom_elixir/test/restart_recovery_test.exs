defmodule LoomRestartRecoveryTest do
  # Restart recovery: a run active when its instance stopped resumes on its own
  # when every in-flight attempt is safe to watch again or to replace, and is
  # suspended for a person otherwise. Needs durable storage (PostgreSQL).
  use ExUnit.Case, async: false
  @moduletag :postgres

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
    options = %{owner: self()}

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
        {"ship", "1"} => %{module: Ship, options: options, effect: :idempotent_mutation}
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
end
