# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomWaitAnyTest do
  # A journaled step waits for the first of a signal, a message, an event or a
  # timeout, and goes on with whichever came.
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  defmodule Agent do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner} = options) do
      order = envelope.input["workflow"]["order"]
      timeout = envelope.input["workflow"]["timeout_ms"] || 60_000
      send(owner, {:waiting, envelope.workflow_id, self()})
      if envelope.input["workflow"]["hold"], do: receive(do: (:go -> :ok))

      branches = %{
        "reply" => :message,
        "approved" => {:signal, "approved", %{"type" => "object", "required" => ["by"]}},
        "paid" => {:event, "payment.completed", [%{path: ["order"], equals: order}]},
        "refunded" => {:event, "payment.refunded", [%{path: ["order"], equals: order}]}
      }

      output =
        case Loom.Journal.wait_any(options, "turn", branches, timeout) do
          {:ok, name, value} -> %{"name" => name, "value" => value}
          :timeout -> %{"name" => "timeout"}
        end

      Loom.Operation.result(envelope, :completed, output)
    end
  end

  defmodule Bad do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner} = options) do
      reply =
        Loom.Journal.wait_any(
          options,
          "bad",
          %{"a" => {:signal, "same"}, "b" => {:signal, "same"}},
          1_000
        )

      send(owner, {:bad, reply})
      Loom.Operation.result(envelope, :completed, %{})
    end
  end

  # Spawns a child, then waits for it to finish or a "stop" signal. With
  # "settle", it first sleeps so the child has finished before the wait.
  defmodule Racer do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner} = options) do
      input = envelope.input["workflow"]
      {:ok, kid} = Loom.Journal.spawn(options, "kid", input["child"], %{})
      if input["settle"], do: :ok = Loom.Journal.sleep(options, "settle", 400)
      key = input["key"] || "kid"

      case Loom.Journal.wait_any(
             options,
             "race",
             %{"done" => {:child, key}, "stop" => {:signal, "stop"}},
             60_000
           ) do
        {:ok, name, value} ->
          if input["tell"], do: send(owner, {:child, kid.workflow_id, value["workflow_id"]})

          Loom.Operation.result(envelope, :completed, %{
            "name" => name,
            "status" => value["status"] || "signal"
          })

        other ->
          send(owner, {:race, other})
          Loom.Operation.result(envelope, :completed, %{"name" => "error"})
      end
    end
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "any"},
    actor: %{id: "user", authority_ref: "grant"}
  }

  @limits %{
    max_steps: 2,
    max_attempts: 3,
    max_duration_ms: 60_000,
    max_output_bytes: 4096,
    max_cost_microunits: 0
  }

  setup do
    options = %{owner: self()}

    i =
      start_supervised!(
        {Loom,
         id: Loom.PostgresTestStorage.id(),
         storage: Loom.PostgresTestStorage.storage(),
         authorization: %{module: Policy, options: %{}},
         operations: %{
           {"agent", "1"} => %{
             module: Agent,
             options: options,
             effect: :read_only,
             journaled: true
           },
           {"bad", "1"} => %{module: Bad, options: options, effect: :read_only, journaled: true},
           {"racer", "1"} => %{
             module: Racer,
             options: options,
             effect: :read_only,
             journaled: true
           }
         }}
      )

    %{i: i}
  end

  defp run!(i, id, input, op \\ "agent") do
    d =
      Loom.Workflow.new("any-#{op}",
        definition_version: "1",
        policy_version: "1",
        limits: @limits
      )
      |> Loom.Workflow.operation("agent", op, "1")

    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, id, id, input))

    run
  end

  defp waiting(i, run) do
    Enum.find_value(1..400, fn _ ->
      {:ok, s} = Loom.get(i, @context, run)
      (hd(s.steps).status == :waiting_signal && s) || (Process.sleep(25) && nil)
    end) || flunk("the step did not wait")
  end

  defp output(i, run) do
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    hd(done.steps).output
  end

  defp signal(i, run, name, value) do
    s = waiting(i, run)

    Loom.signal(i, @context, %{
      schema_version: 1,
      command_id: "sig-#{System.unique_integer([:positive])}",
      workflow_id: run,
      expected_revision: s.revision,
      step_id: "agent",
      signal_name: name,
      value: value
    })
  end

  defp publish(i, type, order) do
    Loom.publish_event(i, @context, %{
      schema_version: 1,
      event_id: "evt-#{System.unique_integer([:positive])}",
      type: type,
      payload: %{"order" => order}
    })
  end

  test "a signal branch wins, checked against its schema", %{i: i} do
    run = run!(i, "signal", %{"order" => "o1"})
    assert %{yield: %{signal_name: "loom:any"}} = hd(waiting(i, run).steps)

    assert {:error, %{code: :signal_not_waiting}} = signal(i, run, "other", %{"by" => "x"})
    assert {:error, %{code: :signal_schema_mismatch}} = signal(i, run, "approved", %{})
    assert {:ok, _} = signal(i, run, "approved", %{"by" => "ana"})
    assert output(i, run) == %{"name" => "approved", "value" => %{"by" => "ana"}}

    # The losing event branches no longer watch: their events start nothing.
    assert {:ok, %{resumed: []}} = publish(i, "payment.completed", "o1")
  end

  test "a message branch wins, whether sent while waiting or before", %{i: i} do
    run = run!(i, "message", %{"order" => "o2"})
    waiting(i, run)

    {:ok, _} =
      Loom.send_message(i, @context, %{workflow_id: run, message_id: "m1", value: "hello"})

    assert %{"name" => "reply", "value" => %{"value" => "hello", "sequence" => 1}} =
             output(i, run)

    # A message already queued when the step begins its wait is taken at once.
    early = run!(i, "early", %{"order" => "o3", "hold" => true})
    assert_receive {:waiting, ^early, agent}, 5_000

    {:ok, _} =
      Loom.send_message(i, @context, %{workflow_id: early, message_id: "m1", value: "first"})

    send(agent, :go)

    assert %{"name" => "reply", "value" => %{"value" => "first"}} = output(i, early)
  end

  test "an event branch wins when a matching event is published", %{i: i} do
    run = run!(i, "event", %{"order" => "o4"})
    waiting(i, run)
    assert {:ok, %{resumed: []}} = publish(i, "payment.refunded", "other-order")
    assert {:ok, %{resumed: [^run]}} = publish(i, "payment.refunded", "o4")

    assert %{"name" => "refunded", "value" => %{"payload" => %{"order" => "o4"}}} =
             output(i, run)

    # The sibling branch's watch went with it.
    assert {:ok, %{resumed: []}} = publish(i, "payment.completed", "o4")
  end

  test "nothing comes: the timeout wins", %{i: i} do
    run = run!(i, "timeout", %{"order" => "o5", "timeout_ms" => 300})
    assert output(i, run) == %{"name" => "timeout"}
  end

  test "branches must be distinct", %{i: i} do
    run!(i, "bad", %{}, "bad")
    assert_receive {:bad, {:error, %{code: :invalid_wait_branches}}}, 5_000
  end

  defp race(i, id, input) do
    quick =
      Loom.Workflow.new("quick", definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.sleep("nap", 300)

    stuck =
      Loom.Workflow.new("stuck", definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.wait("hold", "never", 60_000)

    d =
      Loom.Workflow.new("racer", definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.operation("agent", "racer", "1",
        spawn: %{
          max_children: 2,
          definitions: [%{name: "quick", definition: quick}, %{name: "stuck", definition: stuck}]
        }
      )

    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, id, id, input))

    run
  end

  test "a child run finishing wins its branch", %{i: i} do
    run = race(i, "child-wins", %{"child" => "quick"})
    assert output(i, run) == %{"name" => "done", "status" => "completed"}
  end

  # A rewind starts the step's children again, so the wait is answered by the new
  # run's own child, not by the original's recorded one.
  test "a rewound run waits for its own child", %{i: i} do
    run = race(i, "child-rewound", %{"child" => "quick", "tell" => true})
    assert_receive {:child, spawned, answered}, 5_000
    assert answered == spawned
    assert output(i, run)["name"] == "done"
    {:ok, _} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 5_000)

    {:ok, %{workflow_id: again}} =
      Loom.rewind(i, @context, %{
        schema_version: 1,
        command_id: "rewind-child",
        workflow_id: run,
        step_id: "agent",
        journal: :reuse
      })

    assert_receive {:child, respawned, answered}, 5_000
    assert respawned != spawned
    assert answered == respawned
    assert output(i, again) == %{"name" => "done", "status" => "completed"}
  end

  test "a child that finished before the wait wins at once", %{i: i} do
    run = race(i, "child-first", %{"child" => "quick", "settle" => true})
    assert output(i, run) == %{"name" => "done", "status" => "completed"}
  end

  test "a signal wins while the child still runs; a signal cannot fake the child", %{i: i} do
    run = race(i, "signal-wins", %{"child" => "stuck"})
    assert {:error, %{code: :signal_not_waiting}} = signal(i, run, "child:kid", %{})
    assert {:ok, _} = signal(i, run, "stop", %{})
    assert output(i, run) == %{"name" => "stop", "status" => "signal"}
  end

  test "a branch naming a child this step did not spawn is refused", %{i: i} do
    race(i, "unknown-child", %{"child" => "quick", "key" => "nope"})
    assert_receive {:race, {:error, %{code: :join_unknown_child}}}, 5_000
  end
end
