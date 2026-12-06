defmodule LoomEventWaitTest do
  # Running workflows correlated with published events: a journaled step waits in
  # code for a matching event, and `cancel_on` cancels a run when one arrives.
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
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
