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
    i =
      start_supervised!(
        {Loom,
         id: Loom.PostgresTestStorage.id(),
         storage: Loom.PostgresTestStorage.storage(),
         authorization: %{module: Policy, options: %{}},
         operations: %{
           {"shop.checkout", "1"} => %{
             module: Checkout,
             options: %{},
             effect: :read_only,
             journaled: true
           }
         }}
      )

    %{i: i}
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
  end
end
