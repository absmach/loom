# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomSagaTest do
  # Sagas: a run that ends failed, cancelled or rejected starts one compensation
  # run that undoes its completed steps and journaled calls, newest first.
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  # Does work, or fails finally when the run input names this step in "fail".
  defmodule Work do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner}) do
      step = envelope.input["step"]["name"]
      send(owner, {:did, step})

      if envelope.input["workflow"]["fail"] == step,
        do:
          Loom.Operation.result(envelope, :failed, %{"reason" => "declined"},
            retryable: false,
            receipt_ref: "r"
          ),
        else:
          Loom.Operation.result(envelope, :completed, %{"id" => "#{step}-1"}, receipt_ref: "r")
    end
  end

  # An undo; fails once per undone step when the run asked for it ("flaky").
  defmodule Undo do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner, flaky: flaky}) do
      undo = envelope.input["step"]
      first = :ets.insert_new(flaky, {{undo["workflow_id"], undo["step_id"], undo["call"]}})

      if first and undo["run_input"]["flaky"] do
        Loom.Operation.result(envelope, :failed, %{"reason" => "busy"}, receipt_ref: "r")
      else
        send(owner, {:undid, undo})

        Loom.Operation.result(envelope, :completed, %{"undone" => undo["step_id"]},
          receipt_ref: "r"
        )
      end
    end
  end

  # A journaled step that charges in code, registering the refund, then fails.
  defmodule Checkout do
    @behaviour Loom.Operation
    def execute(envelope, options) do
      refund = %{operation: "undo", operation_version: "1", input: %{"amount" => 5}}
      charge = fn -> {:ok, %{"charge_id" => "ch_1"}} end

      {:ok, charge} =
        Loom.Journal.step(options, "charge", :idempotent_mutation, %{"amount" => 5}, charge,
          compensate: refund
        )

      {:ok, _} = Loom.Journal.step(options, "lookup", :read_only, :null, fn -> {:ok, 1} end)
      send(options.owner, {:charged, charge})

      Loom.Operation.result(envelope, :failed, %{"reason" => "out_of_stock"},
        retryable: false,
        receipt_ref: "r"
      )
    end
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "saga"},
    actor: %{id: "user", authority_ref: "grant"}
  }

  @limits %{
    max_steps: 4,
    max_attempts: 1,
    max_duration_ms: 600_000,
    max_output_bytes: 4096,
    max_cost_microunits: 0
  }

  @undo %{operation: "undo", operation_version: "1"}

  setup do
    flaky = :ets.new(:flaky, [:public, :set])
    options = %{owner: self(), flaky: flaky}

    i =
      start_supervised!(
        {Loom,
         id: Loom.PostgresTestStorage.id(),
         storage: Loom.PostgresTestStorage.storage(),
         authorization: %{module: Policy, options: %{}},
         operations: %{
           {"work", "1"} => %{module: Work, options: options, effect: :idempotent_mutation},
           {"undo", "1"} => %{module: Undo, options: options, effect: :idempotent_mutation},
           {"checkout", "1"} => %{
             module: Checkout,
             options: options,
             effect: :idempotent_mutation,
             journaled: true
           }
         }}
      )

    %{i: i}
  end

  # reserve -> charge -> ship; reserve and charge declare their undo.
  defp order do
    Loom.Workflow.new("order", definition_version: "1", policy_version: "1", limits: @limits)
    |> Loom.Workflow.operation("reserve", "work", "1",
      input: %{"name" => "reserve"},
      compensate: Map.put(@undo, :input, %{"sku" => "book"})
    )
    |> Loom.Workflow.operation("charge", "work", "1",
      dependencies: ["reserve"],
      input: %{"name" => "charge"},
      compensate: @undo
    )
    |> Loom.Workflow.operation("ship", "work", "1",
      dependencies: ["charge"],
      input: %{"name" => "ship"}
    )
  end

  defp submit(i, definition, id, input) do
    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(definition, id, id, input))

    run
  end

  defp compensation(i, run) do
    {:ok, snapshot} = Loom.get(i, @context, run)
    assert %{workflow_id: undo} = snapshot.compensation

    # The compensation run starts when its notification is delivered.
    Enum.find_value(1..200, fn _ ->
      match?({:ok, _}, Loom.get(i, @context, undo)) || (Process.sleep(25) && nil)
    end) || flunk("compensation run #{undo} never started")

    {:ok, done} = Loom.Testing.await_status(i, @context, undo, :completed, timeout: 10_000)
    assert done.compensates == run
    done
  end

  test "a failed run undoes its completed steps newest first, retrying an undo", %{i: i} do
    run = submit(i, order(), "o1", %{"fail" => "ship", "flaky" => true})
    {:ok, _} = Loom.Testing.await_status(i, @context, run, :failed, timeout: 10_000)

    done = compensation(i, run)
    assert Enum.map(done.steps, & &1.id) == ["undo-1-charge", "undo-2-reserve"]

    assert_receive {:undid, charge}, 5_000
    assert_receive {:undid, reserve}, 5_000

    assert %{
             "workflow_id" => ^run,
             "step_id" => "charge",
             "call" => :null,
             "status" => "completed",
             "input" => %{"name" => "charge"},
             "output" => %{"id" => "charge-1"},
             "run_input" => %{"fail" => "ship"}
           } = charge

    assert %{"step_id" => "reserve", "input" => %{"sku" => "book"}} = reserve
    # Each undo failed once and was retried.
    assert Enum.all?(done.steps, &(&1.attempt_count == 2))

    # Exactly one compensation, however often delivery is attempted.
    Process.sleep(300)
    {:ok, %{workflows: undos}} = Loom.list(i, @context, search: "order.compensation")
    assert length(undos) == 1
  end

  test "a completed run, and a run that failed before any undoable work, compensate nothing",
       %{i: i} do
    done = submit(i, order(), "ok", %{})
    {:ok, ok} = Loom.Testing.await_status(i, @context, done, :completed, timeout: 10_000)
    assert ok.compensation == :null

    early = submit(i, order(), "early", %{"fail" => "reserve"})
    {:ok, failed} = Loom.Testing.await_status(i, @context, early, :failed, timeout: 10_000)
    assert failed.compensation == :null
    refute_receive {:undid, _}, 300
  end

  test "an in-code undo registered with a journaled call is compensated with its result",
       %{i: i} do
    definition =
      Loom.Workflow.new("checkout", definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.operation("checkout", "checkout", "1")

    run = submit(i, definition, "c1", %{})
    {:ok, _} = Loom.Testing.await_status(i, @context, run, :failed, timeout: 10_000)

    done = compensation(i, run)
    assert [%{id: "undo-1-checkout"}] = done.steps

    assert_receive {:undid,
                    %{
                      "step_id" => "checkout",
                      "call" => "charge",
                      "status" => "completed",
                      "input" => %{"amount" => 5},
                      "output" => %{"charge_id" => "ch_1"}
                    }},
                   5_000

    {:ok, %{entries: entries}} = Loom.journal(i, @context, run, "checkout")
    assert %{compensate: %{operation: "undo"}} = Enum.find(entries, &(&1.key == "charge"))
  end

  test "a cancelled run undoes what completed before the cancel", %{i: i} do
    definition =
      Loom.Workflow.new("hold", definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.operation("reserve", "work", "1",
        input: %{"name" => "reserve"},
        compensate: @undo
      )
      |> Loom.Workflow.sleep("pause", 3_600_000, dependencies: ["reserve"])

    run = submit(i, definition, "h1", %{})
    assert_receive {:did, "reserve"}, 5_000

    {:ok, snapshot} =
      Enum.find_value(1..200, fn _ ->
        {:ok, s} = Loom.get(i, @context, run)

        if Enum.any?(s.steps, &(&1.id == "pause" and &1.status == :sleeping)),
          do: {:ok, s},
          else: Process.sleep(20) && nil
      end)

    {:ok, _} =
      Loom.cancel(i, @context, %{
        schema_version: 1,
        command_id: "stop",
        workflow_id: run,
        expected_revision: snapshot.revision,
        reason: "customer cancelled"
      })

    {:ok, _} = Loom.Testing.await_status(i, @context, run, :cancelled, timeout: 10_000)
    compensation(i, run)
    assert_receive {:undid, %{"step_id" => "reserve", "status" => "completed"}}, 5_000
  end

  test "an undo denied by outstanding capacity waits for it instead of failing", %{i: i} do
    definition =
      Loom.Workflow.new("full", definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.operation("reserve", "work", "1",
        input: %{"name" => "reserve"},
        compensate: @undo
      )
      |> Loom.Workflow.sleep("pause", 3_600_000, dependencies: ["reserve"])

    run = submit(i, definition, "f1", %{})
    assert_receive {:did, "reserve"}, 5_000

    {:ok, snapshot} =
      Enum.find_value(1..200, fn _ ->
        {:ok, s} = Loom.get(i, @context, run)

        if Enum.any?(s.steps, &(&1.id == "pause" and &1.status == :sleeping)),
          do: {:ok, s},
          else: Process.sleep(20) && nil
      end)

    {:ok, open} = Loom.outstanding_capacity(i, @context)
    {:ok, _} = outstanding(i, open.revision, 0)

    {:ok, _} =
      Loom.cancel(i, @context, %{
        schema_version: 1,
        command_id: "stop",
        workflow_id: run,
        expected_revision: snapshot.revision,
        reason: "customer cancelled"
      })

    {:ok, cancelled} = Loom.Testing.await_status(i, @context, run, :cancelled, timeout: 10_000)
    undo = cancelled.compensation.workflow_id

    Enum.find_value(1..200, fn _ ->
      match?({:ok, _}, Loom.get(i, @context, undo)) || (Process.sleep(25) && nil)
    end) || flunk("compensation run #{undo} never started")

    # The undo is held, not failed: the compensation run waits for capacity.
    {:ok, held} = Loom.Testing.await_status(i, @context, undo, :suspended, timeout: 10_000)
    assert [%{kind: :capacity_blocked}] = held.admission_hold.holds
    refute_received {:undid, _}

    {:ok, full} = Loom.outstanding_capacity(i, @context)
    {:ok, _} = outstanding(i, full.revision, :null)
    {:ok, ready} = Loom.get(i, @context, undo)
    {:ok, _} = Loom.resume(i, @context, Loom.Workflow.resumption(ready, "capacity-back"))

    {:ok, done} = Loom.Testing.await_status(i, @context, undo, :completed, timeout: 10_000)
    assert done.compensates == run
    assert_receive {:undid, %{"step_id" => "reserve", "status" => "completed"}}, 5_000
  end

  defp outstanding(i, revision, limit) do
    Loom.set_outstanding_capacity(i, @context, %{
      schema_version: 1,
      command_id: "outstanding-#{inspect(limit)}",
      expected_revision: revision,
      max_outstanding: limit,
      reason: "saga test"
    })
  end

  test "a rewind of a compensated run runs the undone steps again", %{i: i} do
    run = submit(i, order(), "r1", %{"fail" => "ship"})
    {:ok, _} = Loom.Testing.await_status(i, @context, run, :failed, timeout: 10_000)
    compensation(i, run)
    for _ <- 1..3, do: assert_receive({:did, _}, 2_000)

    {:ok, %{workflow_id: again, reused_steps: reused}} =
      Loom.rewind(i, @context, %{
        schema_version: 1,
        command_id: "again",
        workflow_id: run,
        step_id: "ship"
      })

    assert reused == []

    for step <- ~w(reserve charge ship), do: assert_receive({:did, ^step}, 5_000)
    {:ok, _} = Loom.Testing.await_status(i, @context, again, :failed, timeout: 10_000)
  end

  test "an unknown undo operation is refused at submission", %{i: i} do
    bad =
      Loom.Workflow.new("bad", definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.operation("x", "work", "1",
        compensate: %{operation: "missing", operation_version: "1"}
      )

    assert {:error,
            %{code: :invalid_input, reason: {:unknown_compensation_operation, "missing", "1"}}} =
             Loom.submit(i, @context, Loom.Workflow.submission(bad, "b", "b", %{}))
  end
end
