# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomFaultInjectionTest do
  # The failure test kit: injected crashes at exact journal points, and forced
  # outcomes, show what Loom does when a worker dies mid-effect.
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  # A payment step: charges through the journal, with the idempotency key a
  # payment provider deduplicates on; every real charge is reported.
  defmodule Pay do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner} = options) do
      pay = fn %{idempotency_key: key} ->
        send(owner, {:charged, key, envelope.generation})
        {:ok, %{"charge_id" => "ch_" <> binary_part(key, 5, 8)}}
      end

      {:ok, charge} =
        Loom.Journal.step(options, "charge", :idempotent_mutation, %{"amount" => 5}, pay)

      Loom.Operation.result(envelope, :completed, charge, receipt_ref: "r")
    end
  end

  # A plain mutation step that reports success.
  defmodule Ship do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner}) do
      send(owner, {:shipped, envelope.generation})
      Loom.Operation.result(envelope, :completed, %{"shipped" => true}, receipt_ref: "r")
    end
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "faults"},
    actor: %{id: "user", authority_ref: "grant"}
  }

  @limits %{
    max_steps: 8,
    max_attempts: 3,
    max_duration_ms: 600_000,
    max_output_bytes: 4096,
    max_cost_microunits: 0
  }

  defp start(extra \\ []) do
    options = %{owner: self()}

    start_supervised!(
      Supervisor.child_spec(
        {Loom,
         [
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
             {"ship", "1"} => %{module: Ship, options: options, effect: :uncertain_mutation},
             {"ship.safe", "1"} => %{module: Ship, options: options, effect: :idempotent_mutation}
           }
         ] ++ extra},
        id: make_ref()
      )
    )
  end

  defp run(i, steps, id) do
    definition =
      Enum.reduce(
        steps,
        Loom.Workflow.new("faulty",
          definition_version: "1",
          policy_version: "1",
          limits: @limits
        ),
        fn {step, op, opts}, d -> Loom.Workflow.operation(d, step, op, "1", opts) end
      )

    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(definition, id, id, %{}))

    run
  end

  test "a worker that dies after charging, before the result is recorded, charges once", _ do
    i = start(fault_injection: true)
    {:ok, _} = Loom.Testing.inject_fault(i, %{kind: :crash, key: "charge", at: :after_call})
    run = run(i, [{"pay", "pay", []}], "after-call")

    # The provider saw the charge twice, with one idempotency key: it deduplicates.
    assert_receive {:charged, key, 1}, 5_000
    assert_receive {:charged, ^key, 2}, 5_000
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed)
    [step] = done.steps
    assert step.output["charge_id"] == "ch_" <> binary_part(key, 5, 8)
    assert [%{retry: %{reason: :worker_lost}}, _] = step.attempts
    assert [%{fired: 1}] = Loom.Testing.faults(i)
  end

  test "a worker that dies after the result is recorded never charges again", _ do
    i = start(fault_injection: true)
    {:ok, _} = Loom.Testing.inject_fault(i, %{kind: :crash, key: "charge", at: :after_commit})
    run = run(i, [{"pay", "pay", []}], "after-commit")

    assert_receive {:charged, _, 1}, 5_000
    {:ok, _} = Loom.Testing.await_status(i, @context, run, :completed)
    refute_receive {:charged, _, _}, 200
  end

  test "a worker that dies before the call runs it once, on the replacement", _ do
    i = start(fault_injection: true)
    {:ok, _} = Loom.Testing.inject_fault(i, %{kind: :crash, key: "charge", at: :before_call})
    run = run(i, [{"pay", "pay", []}], "before-call")

    assert_receive {:charged, _, 2}, 5_000
    {:ok, _} = Loom.Testing.await_status(i, @context, run, :completed)
    refute_received {:charged, _, 1}
  end

  test "a lost result of an uncertain mutation suspends the run for a person", _ do
    i = start(fault_injection: true)
    {:ok, _} = Loom.Testing.inject_fault(i, %{kind: :outcome, step: "ship", outcome: :uncertain})
    run = run(i, [{"ship", "ship", []}], "uncertain")

    assert_receive {:shipped, 1}, 5_000
    {:ok, suspended} = Loom.Testing.await_status(i, @context, run, :suspended)
    assert hd(suspended.steps).status == :uncertain
    refute_receive {:shipped, _}, 200
  end

  test "a forced failure goes through the step's retry policy", _ do
    i = start(fault_injection: true)

    {:ok, _} =
      Loom.Testing.inject_fault(i, %{kind: :outcome, step: "ship", outcome: :failed, times: 1})

    run =
      run(i, [{"ship", "ship.safe", [retry: %{max_attempts: 2, initial_delay_ms: 0}]}], "failed")

    assert_receive {:shipped, 1}, 5_000
    assert_receive {:shipped, 2}, 5_000
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed)

    assert [%{status: :failed, retry: %{status: :automatic_retry}}, %{status: :completed}] =
             Enum.sort_by(hd(done.steps).attempts, & &1.number)
  end

  test "faults only fire where they are aimed, and never without the option", _ do
    i = start(fault_injection: true)

    {:ok, _} =
      Loom.Testing.inject_fault(i, %{kind: :crash, key: "charge", at: :after_call, step: "other"})

    run = run(i, [{"pay", "pay", []}], "aimed")
    {:ok, _} = Loom.Testing.await_status(i, @context, run, :completed)
    assert [%{fired: 0}] = Loom.Testing.faults(i)
    assert :ok = Loom.Testing.clear_faults(i)
    assert Loom.Testing.faults(i) == []

    assert {:error, %{code: :invalid_fault}} =
             Loom.Testing.inject_fault(i, %{kind: :crash, key: "charge", at: :sometime})

    plain = start()

    assert {:error, %{code: :fault_injection_disabled}} =
             Loom.Testing.inject_fault(plain, %{kind: :partition, duration_ms: 1_000})
  end
end
