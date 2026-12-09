# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomEventWaitTest do
  # Running workflows correlated with published events: a journaled step waits in
  # code for a matching event, and `cancel_on` cancels a run when one arrives.
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(:signal, _, %{workflow_id: run}, _),
      do: if(:persistent_term.get(__MODULE__, nil) == run, do: :deny, else: :allow)

    def authorize(_, _, _, _), do: :allow
  end

  # Waits for the payment of this run's order, or times out.
  defmodule Checkout do
    @behaviour Loom.Operation
    def execute(envelope, options) do
      order = envelope.input["workflow"]["order"]
      timeout = envelope.input["workflow"]["timeout_ms"] || 60_000

      case Loom.Journal.wait_for_event(
             options,
             "paid",
             "payment.completed",
             [%{path: ["order"], equals: order}],
             timeout
           ) do
        {:ok, event} ->
          Loom.Operation.result(envelope, :completed, %{"payment" => event["payload"]})

        :timeout ->
          Loom.Operation.result(envelope, :completed, %{"payment" => "timed_out"})
      end
    end
  end

  # Waits briefly for the deposit of an order, then for its balance: two waits for
  # the same event type with different filters, the first one timing out.
  defmodule TwoWaits do
    @behaviour Loom.Operation
    def execute(envelope, options) do
      wait = fn key, part, timeout ->
        filter = [%{path: ["part"], equals: part}]
        Loom.Journal.wait_for_event(options, key, "payment.completed", filter, timeout)
      end

      :timeout = wait.("first", "deposit", envelope.input["workflow"]["first_ms"])
      {:ok, event} = wait.("second", "balance", 60_000)
      Loom.Operation.result(envelope, :completed, %{"payment" => event["payload"]})
    end
  end

  # Its effect is unknown until inspected, and is then safe to repeat.
  defmodule Unknown do
    @behaviour Loom.Operation
    def execute(envelope, _), do: Loom.Operation.result(envelope, :uncertain, %{})

    def inspect(envelope, _),
      do: Loom.Operation.result(envelope, :safely_retryable, %{}, receipt_ref: "seen")
  end

  # Waits for both parts of an order's payment, one after the other.
  defmodule Parts do
    @behaviour Loom.Operation
    def execute(envelope, options) do
      filter = [%{path: ["order"], equals: envelope.input["workflow"]["order"]}]

      parts =
        for n <- 1..2 do
          {:ok, event} =
            Loom.Journal.wait_for_event(
              options,
              "part-#{n}",
              "payment.completed",
              filter,
              60_000
            )

          event["payload"]["part"]
        end

      Loom.Operation.result(envelope, :completed, %{"parts" => parts})
    end
  end

  # Waits for a large card or wire payment of this run's order.
  defmodule LargePayment do
    @behaviour Loom.Operation
    def execute(envelope, options) do
      filter = [
        Loom.EventTrigger.filter(["order"], envelope.input["workflow"]["order"]),
        Loom.EventTrigger.filter(["amount"], 100, op: :gte),
        # "card or wire", as a group (the same as op: :in).
        Loom.EventTrigger.any_of([
          Loom.EventTrigger.filter(["method"], "card"),
          Loom.EventTrigger.filter(["method"], "wire")
        ]),
        Loom.EventTrigger.filter(["test"], false, op: :exists)
      ]

      {:ok, event} =
        Loom.Journal.wait_for_event(options, "paid", "payment.completed", filter, 60_000)

      Loom.Operation.result(envelope, :completed, %{"payment" => event["payload"]})
    end
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "events"},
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
    spec = [
      id: Loom.PostgresTestStorage.id(),
      storage: Loom.PostgresTestStorage.storage(),
      authorization: %{module: Policy, options: %{}},
      operations: %{
        {"shop.checkout", "1"} => %{
          module: Checkout,
          options: %{},
          effect: :read_only,
          journaled: true
        },
        {"shop.two", "1"} => %{
          module: TwoWaits,
          options: %{},
          effect: :read_only,
          journaled: true
        },
        {"shop.unknown", "1"} => %{module: Unknown, options: %{}, effect: :idempotent_mutation},
        {"shop.parts", "1"} => %{
          module: Parts,
          options: %{},
          effect: :read_only,
          journaled: true
        },
        {"shop.large", "1"} => %{
          module: LargePayment,
          options: %{},
          effect: :read_only,
          journaled: true
        }
      }
    ]

    %{i: start_supervised!(Supervisor.child_spec({Loom, spec}, id: :loom)), spec: spec}
  end

  defp checkout,
    do:
      Loom.Workflow.new("checkout", definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.operation("pay", "shop.checkout", "1")

  defp run!(i, definition, id, input) do
    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(definition, id, id, input))

    run
  end

  defp publish(i, id, type, payload) do
    {:ok, reply} =
      Loom.publish_event(i, @context, %{
        schema_version: 1,
        event_id: id,
        type: type,
        payload: payload
      })

    reply
  end

  defp await_step(i, run, status) do
    Enum.find_value(1..200, fn _ ->
      {:ok, snapshot} = Loom.get(i, @context, run)
      if hd(snapshot.steps).status == status, do: snapshot, else: Process.sleep(20) && nil
    end) || flunk("step never reached #{status}")
  end

  test "a step waiting for an event resumes only for a matching one", %{i: i} do
    run = run!(i, checkout(), "o1", %{"order" => "A-1"})
    await_step(i, run, :waiting_signal)

    assert %{resumed: [], cancelled: []} =
             publish(i, "e1", "payment.completed", %{"order" => "B-2"})

    assert %{resumed: []} = publish(i, "e2", "invoice.sent", %{"order" => "A-1"})

    assert %{resumed: [^run]} =
             publish(i, "e3", "payment.completed", %{"order" => "A-1", "amount" => 10})

    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert hd(done.steps).output == %{"payment" => %{"order" => "A-1", "amount" => 10}}

    # Delivered once: publishing the same event again resumes nothing.
    assert %{resumed: []} =
             publish(i, "e3", "payment.completed", %{"order" => "A-1", "amount" => 10})
  end

  defp two_waits,
    do:
      Loom.Workflow.new("two", definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.operation("pay", "shop.two", "1")

  defp await_wait(i, run, key) do
    Enum.find_value(1..200, fn _ ->
      {:ok, %{entries: entries}} = Loom.journal(i, @context, run, "pay")
      {:ok, snapshot} = Loom.get(i, @context, run)

      (hd(snapshot.steps).status == :waiting_signal and
         Enum.any?(entries, &(&1.key == key and &1.status == :waiting))) ||
        (Process.sleep(20) && nil)
    end) || flunk("the step never waited at #{key}")
  end

  defp watches(i) do
    id = {:event_watches, @context.scope, "payment.completed"}
    :loom_store.get(:loom_services.store(:loom_instance.options(i)), :capacity_controls, id)
  end

  test "an event for a wait that timed out does not answer the step's next wait", %{i: i} do
    run = run!(i, two_waits(), "two", %{"first_ms" => 100})
    await_wait(i, run, "second")

    assert %{resumed: []} = publish(i, "d1", "payment.completed", %{"part" => "deposit"})
    assert %{resumed: [^run]} = publish(i, "b1", "payment.completed", %{"part" => "balance"})
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert hd(done.steps).output == %{"payment" => %{"part" => "balance"}}
  end

  # A release up to v0.3.0 left the watch of a timed-out wait behind.
  test "a watch left by an earlier wait never answers a later one", %{i: i} do
    run = run!(i, two_waits(), "left", %{"first_ms" => 1_500})
    await_wait(i, run, "first")
    {:ok, left} = watches(i)
    {:capacity_control, id, %{watches: first}} = left
    await_wait(i, run, "second")
    {:ok, {:capacity_control, ^id, %{watches: second} = data}} = watches(i)

    :ok =
      :loom_store.put(
        :loom_services.store(:loom_instance.options(i)),
        :capacity_controls,
        {:capacity_control, id, %{data | watches: Map.merge(first, second)}}
      )

    assert %{resumed: []} = publish(i, "d2", "payment.completed", %{"part" => "deposit"})
    assert %{resumed: [^run]} = publish(i, "b2", "payment.completed", %{"part" => "balance"})
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert hd(done.steps).output == %{"payment" => %{"part" => "balance"}}
  end

  # The runs of a scope share one record of watches per event type. A wait ending
  # on its timeout is no part of a larger commit, so it must not write back what
  # it read before another run recorded its watch. (In memory, reads wait for the
  # other commit too, so only PostgreSQL shows it.)
  @tag :postgres
  test "a wait that ends keeps the watch another run is recording", %{i: i} do
    run = run!(i, two_waits(), "ends", %{"first_ms" => 60_000})
    await_wait(i, run, "first")
    store = :loom_services.store(:loom_instance.options(i))
    {:ok, {:capacity_control, id, %{watches: watches}}} = watches(i)
    [{{:wait, ^run, task_id, "first"} = ended, watch}] = Map.to_list(watches)
    {:ok, task} = :loom_store.get(store, :tasks, task_id)
    other = {:wait, "other-run", "other-task", "k"}
    test = self()

    recording =
      Task.async(fn ->
        :loom_store.transaction(store, fn ->
          {:ok, {_, _, data}} = :loom_store.get(store, :capacity_controls, id)
          send(test, :read)
          Process.sleep(300)
          next = %{data | watches: Map.put(data.watches, other, watch)}
          :loom_store.put(store, :capacity_controls, {:capacity_control, id, next})
        end)
      end)

    assert_receive :read, 5_000
    wait = %{key: "first", signal_name: "event:payment.completed"}
    :ok = :loom_event_wait.unwatch(store, task, wait)
    :ok = Task.await(recording)

    {:ok, {:capacity_control, _, %{watches: left}}} = watches(i)
    refute Map.has_key?(left, ended)
    assert Map.has_key?(left, other)
  end

  # An event published while the run is paused is not lost, and the step still
  # waits for the next one: the watch outlives the pause.
  test "a step waiting for an event while its run is paused still gets one", %{i: i} do
    run = run!(i, checkout(), "o-paused", %{"order" => "P-1"})
    await_step(i, run, :waiting_signal)
    command = &%{schema_version: 1, command_id: &1, workflow_id: run, reason: "test"}
    {:ok, _} = Loom.pause(i, @context, command.("pause"))
    publish(i, "p1", "payment.completed", %{"order" => "P-1", "n" => 1})
    {:ok, _} = Loom.unpause(i, @context, command.("unpause"))
    publish(i, "p2", "payment.completed", %{"order" => "P-1", "n" => 2})
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert %{"payment" => %{"order" => "P-1"}} = hd(done.steps).output
  end

  # A restart suspends the run (explicit recovery). An event published while it
  # is suspended is kept for the step, which takes it once the run resumes.
  @tag :postgres
  test "an event published while the run is suspended reaches the step on resume",
       %{spec: spec} do
    explicit = spec ++ [restart_recovery: :explicit]
    :ok = stop_supervised(:loom)
    i = start_supervised!(Supervisor.child_spec({Loom, explicit}, id: :loom))
    run = run!(i, checkout(), "o-suspended", %{"order" => "S-1"})
    await_step(i, run, :waiting_signal)
    :ok = stop_supervised(:loom)
    i = start_supervised!(Supervisor.child_spec({Loom, explicit}, id: :loom))
    {:ok, held} = Loom.Testing.await_status(i, @context, run, :suspended, timeout: 10_000)
    publish(i, "s1", "payment.completed", %{"order" => "S-1", "n" => 1})
    {:ok, _} = Loom.resume(i, @context, Loom.Workflow.resumption(held, "resume"))
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert hd(done.steps).output == %{"payment" => %{"order" => "S-1", "n" => 1}}
  end

  test "a wait matches with comparisons, lists and presence", %{i: i} do
    definition =
      Loom.Workflow.new("large", definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.operation("pay", "shop.large", "1")

    run = run!(i, definition, "big", %{"order" => "A-9"})
    await_step(i, run, :waiting_signal)

    for {id, payload} <- [
          {"s1", %{"order" => "A-9", "amount" => 99.5, "method" => "card"}},
          {"s2", %{"order" => "A-9", "amount" => 150, "method" => "cash"}},
          {"s3", %{"order" => "A-9", "amount" => 150, "method" => "card", "test" => true}},
          {"s4", %{"order" => "A-9", "method" => "card"}}
        ] do
      assert %{resumed: []} = publish(i, id, "payment.completed", payload)
    end

    match = %{"order" => "A-9", "amount" => 150, "method" => "wire"}
    assert %{resumed: [^run]} = publish(i, "s5", "payment.completed", match)
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert hd(done.steps).output == %{"payment" => match}
  end

  test "cancel_on filters the event payload as well as matching the input", %{i: i} do
    definition =
      Loom.Workflow.new("subscription",
        definition_version: "1",
        policy_version: "1",
        limits: @limits,
        cancel_on: [
          %{
            event_type: "subscription.changed",
            match: [%{event: ["user_id"], input: ["user_id"]}],
            filter: [Loom.EventTrigger.filter(["status"], ["cancelled", "refunded"], op: :in)]
          }
        ]
      )
      |> Loom.Workflow.wait("hold", "go", 60_000)

    run = run!(i, definition, "sub1", %{"user_id" => "u-7"})
    await_step(i, run, :waiting_signal)

    assert %{cancelled: []} =
             publish(i, "c1", "subscription.changed", %{
               "user_id" => "u-7",
               "status" => "upgraded"
             })

    assert %{cancelled: [^run]} =
             publish(i, "c2", "subscription.changed", %{
               "user_id" => "u-7",
               "status" => "refunded"
             })
  end

  test "an event wait times out like a signal wait", %{i: i} do
    run = run!(i, checkout(), "o2", %{"order" => "A-2", "timeout_ms" => 200})
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert hd(done.steps).output == %{"payment" => "timed_out"}
  end

  test "cancel_on cancels only the runs whose input matches the event", %{i: i} do
    definition =
      Loom.Workflow.new("onboarding",
        definition_version: "1",
        policy_version: "1",
        limits: @limits,
        cancel_on: [
          %{event_type: "user.deleted", match: [%{event: ["user_id"], input: ["user_id"]}]}
        ]
      )
      |> Loom.Workflow.wait("hold", "go", 60_000)

    keep = run!(i, definition, "u1", %{"user_id" => "u-1"})
    stop = run!(i, definition, "u2", %{"user_id" => "u-2"})
    await_step(i, stop, :waiting_signal)

    assert %{cancelled: [^stop], resumed: []} =
             publish(i, "d1", "user.deleted", %{"user_id" => "u-2"})

    {:ok, _} = Loom.Testing.await_status(i, @context, stop, :cancelled, timeout: 10_000)
    {:ok, %{status: :running}} = Loom.get(i, @context, keep)
  end

  defp cancellable(name) do
    Loom.Workflow.new(name,
      definition_version: "1",
      policy_version: "1",
      limits: @limits,
      cancel_on: [
        %{event_type: "user.deleted", match: [%{event: ["user_id"], input: ["user_id"]}]}
      ]
    )
  end

  # The cancel names the revision it read. A run making progress moves on in
  # between, and the event must not be lost for that.
  test "cancel_on cancels a run whose revision keeps moving", %{i: i} do
    definition = Loom.Workflow.wait(cancellable("busy"), "hold", "go", 60_000)

    runs =
      for n <- 1..12 do
        user = "busy-#{n}"
        run = run!(i, definition, user, %{"user_id" => user})
        await_step(i, run, :waiting_signal)

        event = fn -> publish(i, "gone-#{n}", "user.deleted", %{"user_id" => user}) end
        while_moving(i, run, event)
        run
      end

    for run <- runs, do: {:ok, _} = Loom.Testing.await_status(i, @context, run, :cancelled)
  end

  # Changes the run's revision all the time `fun` runs, as a busy run does.
  defp while_moving(i, run, fun) do
    mover =
      Task.async(fn ->
        Enum.reduce_while(1..10_000, nil, fn k, _ ->
          command = &%{schema_version: 1, command_id: &1, workflow_id: run, reason: "move"}
          id = System.unique_integer([:positive])
          Loom.pause(i, @context, command.("p-#{id}-#{k}"))
          Loom.unpause(i, @context, command.("u-#{id}-#{k}"))
          if stopped?(), do: {:halt, :ok}, else: {:cont, nil}
        end)
      end)

    Process.sleep(20)
    result = fun.()
    Process.sleep(50)
    send(mover.pid, :stop)
    Task.await(mover, 30_000)
    result
  end

  defp stopped? do
    receive do
      :stop -> true
    after
      0 -> false
    end
  end

  test "an event reaches a step waiting in a run whose revision keeps moving", %{i: i} do
    for n <- 1..12 do
      run = run!(i, checkout(), "moving-#{n}", %{"order" => "M-#{n}"})
      await_step(i, run, :waiting_signal)
      event = fn -> publish(i, "m-#{n}", "payment.completed", %{"order" => "M-#{n}"}) end
      while_moving(i, run, event)
      {:ok, _} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 5_000)
    end
  end

  # A webhook delivers an event again after the step went on to its next wait for
  # the same kind of event: the step does not take it twice, and still waits.
  test "an event delivered again leaves the step's next wait open", %{i: i} do
    definition =
      Loom.Workflow.new("again", definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.operation("pay", "shop.parts", "1")

    run = run!(i, definition, "again", %{"order" => "R-1"})
    await_wait(i, run, "part-1")
    part = &%{"order" => "R-1", "part" => &1}
    assert %{resumed: [^run]} = publish(i, "r1", "payment.completed", part.(1))
    await_wait(i, run, "part-2")
    assert %{resumed: []} = publish(i, "r1", "payment.completed", part.(1))
    assert %{resumed: [^run]} = publish(i, "r2", "payment.completed", part.(2))
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert hd(done.steps).output == %{"parts" => [1, 2]}
  end

  # Over the limit, recording a watch drops those no longer needed: not that of a
  # wait whose run is suspended, which goes on when the run resumes.
  test "an event too large for the run is reported, and the step waits on", %{i: i} do
    run = run!(i, checkout(), "large", %{"order" => "o-large"})
    await_step(i, run, :waiting_signal)
    payload = %{"order" => "o-large", "note" => String.duplicate("x", 5_000)}

    assert %{resumed: [], refused: [%{workflow_id: ^run, code: :output_limit_exceeded}]} =
             publish(i, "evt-large", "payment.completed", payload)

    assert %{resumed: [^run], refused: []} =
             publish(i, "evt-small", "payment.completed", %{"order" => "o-large"})

    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed)
    assert hd(done.steps).output == %{"payment" => %{"order" => "o-large"}}
  end

  test "an event the run's policy forbids is reported, and the step waits on", %{i: i} do
    run = run!(i, checkout(), "denied", %{"order" => "o-denied"})
    await_step(i, run, :waiting_signal)
    on_exit(fn -> :persistent_term.erase(Policy) end)
    :persistent_term.put(Policy, run)

    assert %{resumed: [], refused: [%{workflow_id: ^run, code: :forbidden}]} =
             publish(i, "evt-denied", "payment.completed", %{"order" => "o-denied"})

    :persistent_term.erase(Policy)

    assert %{resumed: [^run], refused: []} =
             publish(i, "evt-allowed", "payment.completed", %{"order" => "o-denied"})
  end

  test "a suspended run's wait keeps its watch when others are dropped", %{i: i} do
    definition =
      checkout()
      |> Loom.Workflow.wait("go", "go", 60_000)
      |> Loom.Workflow.operation("unknown", "shop.unknown", "1", dependencies: ["go"])

    definition = %{definition | limits: %{definition.limits | max_steps: 4}}
    run = run!(i, definition, "kept", %{"order" => "K-1"})
    waiting = await_step(i, run, :waiting_signal)

    {:ok, _} =
      Loom.signal(i, @context, %{
        schema_version: 1,
        command_id: "go",
        workflow_id: run,
        expected_revision: waiting.revision,
        step_id: "go",
        signal_name: "go",
        value: %{}
      })

    {:ok, _} = Loom.Testing.await_status(i, @context, run, :suspended, timeout: 10_000)
    {:ok, {:capacity_control, id, %{watches: watches} = data}} = watches(i)
    assert [{:wait, ^run, _, "paid"} = kept] = Map.keys(watches)
    over = Map.new(1..1_000, &{{:wait, "gone-#{&1}", "t", "k"}, watches[kept]})

    :ok =
      :loom_store.put(
        :loom_services.store(:loom_instance.options(i)),
        :capacity_controls,
        {:capacity_control, id, %{data | watches: Map.merge(over, watches)}}
      )

    next = run!(i, checkout(), "next", %{"order" => "K-2"})
    await_step(i, next, :waiting_signal)
    {:ok, {:capacity_control, _, %{watches: left}}} = watches(i)
    assert map_size(left) == 2 and Map.has_key?(left, kept)
  end

  # A run suspended on an unknown effect cannot be cancelled yet (as Loom.cancel/3
  # is refused). The event still counts: the run ends once the effect is settled.
  test "cancel_on cancels a suspended run once its effect is known", %{i: i} do
    definition = Loom.Workflow.operation(cancellable("unknown"), "pay", "shop.unknown", "1")
    run = run!(i, definition, "s1", %{"user_id" => "u-s"})
    {:ok, snap} = Loom.Testing.await_status(i, @context, run, :suspended)

    assert %{cancelled: []} = publish(i, "gone-s", "user.deleted", %{"user_id" => "u-s"})
    {:ok, %{status: :suspended}} = Loom.get(i, @context, run)

    attempt = hd(hd(snap.steps).attempts).attempt_id
    check = Loom.Workflow.reconciliation(snap, "pay", attempt, "inspect")
    {:ok, _} = Loom.reconcile(i, @context, check)
    {:ok, _} = Loom.Testing.await_status(i, @context, run, :cancelled, timeout: 10_000)
  end

  test "event waits and cancel_on are validated" do
    assert {:error, %{reason: _}} =
             Loom.Workflow.validate(
               Loom.Workflow.new("x",
                 definition_version: "1",
                 policy_version: "1",
                 limits: @limits,
                 cancel_on: [%{event_type: "e", match: [%{event: [], input: ["a"]}]}]
               )
               |> Loom.Workflow.wait("hold", "go", 1000)
             )

    base = fn options ->
      Loom.Workflow.new(
        "x",
        [definition_version: "1", policy_version: "1", limits: @limits] ++ options
      )
      |> Loom.Workflow.wait("hold", "go", 1000)
    end

    assert {:error, %{reason: :invalid_comparison}} =
             Loom.Workflow.validate(
               base.(cancel_on: [%{event_type: "e", filter: [%{path: ["s"], gt: [1]}]}])
             )

    assert {:ok, _} =
             Loom.Workflow.validate(
               base.(cancel_on: [%{event_type: "e", filter: [%{path: ["s"], starts_with: "x"}]}])
             )

    branch =
      Loom.Workflow.new("y", definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.wait("a", "go", 1000)

    assert {:ok, _} =
             Loom.Workflow.validate(
               Loom.Workflow.sleep(branch, "b", 10,
                 dependencies: ["a"],
                 run_if: Loom.Workflow.run_if("a", ["score"], 0.8, op: :gte)
               )
             )

    assert {:error, %{reason: :invalid_comparison}} =
             Loom.Workflow.validate(
               Loom.Workflow.sleep(branch, "b", 10,
                 dependencies: ["a"],
                 run_if: Loom.Workflow.run_if("a", ["score"], true, op: :gte)
               )
             )
  end
end
