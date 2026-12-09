# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomPauseTest do
  # Pausing one run: no new attempt starts, a running journaled step stops at
  # its next call, and unpausing resumes it without repeating recorded calls.
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  # An agent of three journaled calls. Call "a" reports itself and waits for
  # the test's go-ahead, so the test can pause the run while it is running.
  defmodule Agent do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner} = options) do
      call = fn name ->
        {:ok, _} =
          Loom.Journal.step(options, name, :read_only, fn ->
            send(owner, {:called, name, envelope.generation, self()})
            if name == "a", do: receive(do: (:go -> :ok))
            {:ok, %{"done" => name}}
          end)
      end

      Enum.each(~w(a b c), call)
      Loom.Operation.result(envelope, :completed, %{"calls" => 3})
    end
  end

  # A plain step that reports itself and waits for the go-ahead.
  defmodule Work do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner}) do
      send(owner, {:work, envelope.input["step"]["name"], self()})
      receive(do: (:go -> :ok))
      Loom.Operation.result(envelope, :completed, %{}, receipt_ref: "r")
    end
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "pause"},
    actor: %{id: "operator", authority_ref: "grant"}
  }

  @limits %{
    max_steps: 8,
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
        {"agent", "1"} => %{module: Agent, options: options, effect: :read_only, journaled: true},
        {"work", "1"} => %{module: Work, options: options, effect: :idempotent_mutation}
      }
    ]

    %{spec: spec, i: start(spec)}
  end

  defp start(spec), do: start_supervised!(Supervisor.child_spec({Loom, spec}, id: :loom))

  defp new(name),
    do: Loom.Workflow.new(name, definition_version: "1", policy_version: "1", limits: @limits)

  defp submit(i, definition, id) do
    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(definition, id, id, %{}))

    run
  end

  defp pause(i, run, id \\ "pause"),
    do:
      Loom.pause(i, @context, %{
        schema_version: 1,
        command_id: id,
        workflow_id: run,
        reason: "inspect"
      })

  defp unpause(i, run, id \\ "unpause"),
    do:
      Loom.unpause(i, @context, %{
        schema_version: 1,
        command_id: id,
        workflow_id: run,
        reason: "looks fine"
      })

  defp step(i, run, id) do
    {:ok, s} = Loom.get(i, @context, run)
    Enum.find(s.steps, &(&1.id == id))
  end

  defp eventually(fun) do
    Enum.find_value(1..400, fn _ -> fun.() || (Process.sleep(25) && nil) end) ||
      flunk("condition never held")
  end

  test "a running agent stops at its next call and resumes without repeating one", c do
    run =
      submit(c.i, new("paused-agent") |> Loom.Workflow.operation("agent", "agent", "1"), "agent")

    assert_receive {:called, "a", 1, worker}, 5_000

    assert {:ok, %{accepted: true}} = pause(c.i, run)
    send(worker, :go)

    # "a" was running and is recorded; "b" does not run, and the step waits.
    eventually(fn -> step(c.i, run, "agent").status == :waiting_signal end)
    refute_receive {:called, "b", _, _}, 300
    {:ok, paused} = Loom.get(c.i, @context, run)
    assert paused.status == :paused
    assert %{reason: "inspect", actor_id: "operator"} = paused.pause

    assert {:ok, %{accepted: true}} = unpause(c.i, run)
    assert_receive {:called, "b", 2, _}, 5_000
    assert_receive {:called, "c", 2, _}, 5_000
    {:ok, done} = Loom.Testing.await_status(c.i, @context, run, :completed, timeout: 10_000)
    assert done.pause == :null
    refute_received {:called, "a", _, _}

    {:ok, %{events: events}} = Loom.events(c.i, @context, run)
    types = Enum.map(events, & &1.type)
    assert "workflow_paused" in types and "workflow_unpaused" in types
  end

  test "a step that is ready does not start while its run is paused", c do
    d =
      new("paused-flow")
      |> Loom.Workflow.operation("first", "work", "1", input: %{"name" => "first"})
      |> Loom.Workflow.operation("second", "work", "1",
        input: %{"name" => "second"},
        dependencies: ["first"]
      )

    run = submit(c.i, d, "flow")
    assert_receive {:work, "first", first}, 5_000
    {:ok, _} = pause(c.i, run)
    send(first, :go)

    eventually(fn -> step(c.i, run, "first").status == :completed end)
    refute_receive {:work, "second", _}, 500

    {:ok, %{workflows: listed}} = Loom.list(c.i, @context, status: :paused)
    assert Enum.map(listed, & &1.workflow_id) == [run]

    {:ok, _} = unpause(c.i, run)
    assert_receive {:work, "second", second}, 5_000
    send(second, :go)
    {:ok, _} = Loom.Testing.await_status(c.i, @context, run, :completed, timeout: 10_000)
  end

  test "pausing twice, unpausing a running run and engine signals are refused", c do
    d = new("paused-wait") |> Loom.Workflow.wait("hold", "go", 600_000)
    run = submit(c.i, d, "refusals")
    eventually(fn -> step(c.i, run, "hold").status == :waiting_signal end)

    assert {:error, %{code: :run_not_paused}} = unpause(c.i, run)
    assert {:ok, _} = pause(c.i, run)
    assert {:ok, %{accepted: true}} = pause(c.i, run)
    assert {:error, %{code: :run_paused}} = pause(c.i, run, "again")

    {:ok, s} = Loom.get(c.i, @context, run)

    assert {:error, %{code: :reserved_signal}} =
             Loom.signal(c.i, @context, %{
               schema_version: 1,
               command_id: "fake",
               workflow_id: run,
               expected_revision: s.revision,
               step_id: "hold",
               signal_name: "loom:unpause",
               value: :null
             })

    {:ok, _} =
      Loom.cancel(c.i, @context, %{
        schema_version: 1,
        command_id: "stop",
        workflow_id: run,
        expected_revision: s.revision,
        reason: "done"
      })

    {:ok, _} = Loom.Testing.await_status(c.i, @context, run, :cancelled, timeout: 10_000)
  end

  # The queued attempt is the one that runs after the last unpause.
  test "a run paused while its step is queued keeps its attempt", c do
    :ok = stop_supervised(:loom)
    # A new instance: PostgreSQL keeps the limit the first one was started with.
    i =
      start(Keyword.merge(c.spec, id: Loom.PostgresTestStorage.id(), capacity: %{max_workers: 1}))

    work = &Loom.Workflow.operation(&1, "work", "work", "1", input: %{"name" => &2})
    submit(i, new("busy") |> work.("busy"), "busy")
    assert_receive {:work, "busy", worker}, 5_000

    run = submit(i, new("queued") |> work.("queued"), "queued")
    attempts = fn -> Enum.map(step(i, run, "work").attempts, &{&1.attempt_id, &1.status}) end
    eventually(fn -> match?([{_, :queued}], attempts.()) end)
    [{attempt, :queued}] = attempts.()

    for n <- 1..4 do
      {:ok, _} = pause(i, run, "pause-#{n}")
      {:ok, _} = unpause(i, run, "unpause-#{n}")
    end

    {:ok, _} = pause(i, run, "pause-5")
    send(worker, :go)
    refute_receive {:work, "queued", _}, 300
    assert [{^attempt, :queued}] = attempts.()
    {:ok, _} = unpause(i, run, "unpause-5")
    assert_receive {:work, "queued", worker}, 5_000
    send(worker, :go)
    {:ok, _} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert [{^attempt, :completed}] = attempts.()
  end

  @tag :postgres
  test "a paused run stays paused across a restart and resumes when unpaused", c do
    run =
      submit(
        c.i,
        new("paused-restart") |> Loom.Workflow.operation("agent", "agent", "1"),
        "restart"
      )

    assert_receive {:called, "a", 1, worker}, 5_000
    {:ok, _} = pause(c.i, run)
    send(worker, :go)
    eventually(fn -> step(c.i, run, "agent").status == :waiting_signal end)

    :ok = stop_supervised(:loom)
    i = start(c.spec)
    Process.sleep(500)
    {:ok, still} = Loom.get(i, @context, run)
    assert still.status == :paused
    refute_received {:called, "b", _, _}

    eventually(fn -> match?({:ok, _}, unpause(i, run)) end)
    assert_receive {:called, "b", _, _}, 5_000
    {:ok, _} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
  end
end
