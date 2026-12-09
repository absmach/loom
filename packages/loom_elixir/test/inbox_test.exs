# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomInboxTest do
  # Run inbox: messages sent to a running run queue until a journaled step
  # receives them, in order and once, whether or not the step waits at that time.
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  # A chat session: receives messages until "bye", then reports what it heard.
  defmodule Chat do
    @behaviour Loom.Operation
    def execute(envelope, options), do: loop(envelope, options, 1, [])

    defp loop(envelope, options, n, heard) do
      timeout = envelope.input["workflow"]["timeout_ms"] || 60_000

      case Loom.Journal.receive_message(options, "m#{n}", timeout) do
        {:ok, %{"value" => "bye"}} ->
          Loom.Operation.result(envelope, :completed, %{"heard" => Enum.reverse(heard)})

        {:ok, %{"value" => value, "sequence" => ^n}} ->
          loop(envelope, options, n + 1, [value | heard])

        :timeout ->
          Loom.Operation.result(envelope, :completed, %{"timed_out" => Enum.reverse(heard)})
      end
    end
  end

  # Checks for steering input without waiting.
  defmodule Poll do
    @behaviour Loom.Operation
    def execute(envelope, options) do
      output =
        case Loom.Journal.receive_message(options, "poll", 0) do
          :empty -> "empty"
          {:ok, %{"value" => value}} -> value
        end

      Loom.Operation.result(envelope, :completed, %{"polled" => output})
    end
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "inbox"},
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
           {"agent.chat", "1"} => %{
             module: Chat,
             options: %{},
             effect: :read_only,
             journaled: true
           },
           {"agent.poll", "1"} => %{
             module: Poll,
             options: %{},
             effect: :read_only,
             journaled: true
           }
         }}
      )

    %{i: i}
  end

  defp run!(i, operation, id, input \\ %{}) do
    definition =
      Loom.Workflow.new(id, definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.operation("agent", operation, "1")

    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(definition, id, id, input))

    run
  end

  defp send!(i, run, id, value) do
    {:ok, reply} =
      Loom.send_message(i, @context, %{workflow_id: run, message_id: id, value: value})

    reply.sequence
  end

  defp await_step(i, run, status) do
    Enum.find_value(1..200, fn _ ->
      {:ok, snapshot} = Loom.get(i, @context, run)
      if hd(snapshot.steps).status == status, do: snapshot, else: Process.sleep(20) && nil
    end) || flunk("step never reached #{status}")
  end

  test "messages queue and are received in order, once, waiting or not", %{i: i} do
    run = run!(i, "agent.chat", "chat1")

    # Sent before the step receives: queued.
    assert send!(i, run, "a", "hello") == 1
    await_step(i, run, :waiting_signal)

    # Sent while the step waits: wakes it. A resend is harmless.
    assert send!(i, run, "b", "again") == 2
    assert send!(i, run, "b", "again") == 2

    assert {:error, %{code: :idempotency_conflict}} =
             Loom.send_message(i, @context, %{workflow_id: run, message_id: "b", value: "other"})

    assert send!(i, run, "c", "bye") == 3

    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert hd(done.steps).output == %{"heard" => ["hello", "again"]}

    assert {:error, %{code: :workflow_not_active}} =
             Loom.send_message(i, @context, %{workflow_id: run, message_id: "d", value: 1})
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

  # An accepted message wakes the step waiting for it, also when the run's
  # revision moves on while it is delivered.
  test "a message wakes a step in a run whose revision keeps moving", %{i: i} do
    for n <- 1..12 do
      run = run!(i, "agent.chat", "moving-#{n}")
      await_step(i, run, :waiting_signal)
      while_moving(i, run, fn -> send!(i, run, "bye", "bye") end)
      {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 5_000)
      # Nor does a pause that meets an attempt on its way to a worker end it.
      for %{status: status} <- hd(done.steps).attempts,
          do: assert(status in [:yielded, :completed])
    end
  end

  test "a receive times out without a message", %{i: i} do
    run = run!(i, "agent.chat", "chat2", %{"timeout_ms" => 200})
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert hd(done.steps).output == %{"timed_out" => []}
  end

  test "a zero-timeout receive never waits", %{i: i} do
    run = run!(i, "agent.poll", "poll1")
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert hd(done.steps).output == %{"polled" => "empty"}
  end

  test "messages are validated" do
    assert {:error, %{code: _}} =
             Loom.send_message(nil, @context, %{workflow_id: "w", message_id: "", value: 1})
  end

  describe "message_with_start" do
    defp with_start(i, key, message_id, value) do
      definition =
        Loom.Workflow.new("chat", definition_version: "1", policy_version: "1", limits: @limits)
        |> Loom.Workflow.operation("agent", "agent.chat", "1")

      Loom.message_with_start(i, @context, %{
        key: key,
        message_id: message_id,
        value: value,
        submission: Loom.Workflow.submission(definition, "ignored", key, %{})
      })
    end

    test "starts the key's run, messages it while active, and starts the next after it ends",
         %{i: i} do
      assert {:ok, %{workflow_id: run, generation: 1, started: true, sequence: 1}} =
               with_start(i, "ticket-7", "m1", "hello")

      assert {:ok, %{workflow_id: ^run, started: false, sequence: 2}} =
               with_start(i, "ticket-7", "m2", "more")

      # A retried call returns the same sequence; it never queues twice.
      assert {:ok, %{workflow_id: ^run, sequence: 2}} = with_start(i, "ticket-7", "m2", "more")
      assert {:ok, %{sequence: 3}} = with_start(i, "ticket-7", "m3", "bye")

      {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
      assert hd(done.steps).output == %{"heard" => ["hello", "more"]}

      assert {:ok, %{workflow_id: next, generation: 2, started: true, sequence: 1}} =
               with_start(i, "ticket-7", "m4", "again")

      assert next != run
      assert {:ok, %{workflow_id: other, generation: 1}} = with_start(i, "ticket-8", "x", "hi")
      assert other not in [run, next]
    end

    test "concurrent first calls reach one run", %{i: i} do
      replies =
        1..4
        |> Enum.map(fn n -> Task.async(fn -> with_start(i, "race", "r#{n}", "v#{n}") end) end)
        |> Enum.map(&Task.await(&1, 10_000))

      assert [_] = replies |> Enum.map(fn {:ok, %{workflow_id: w}} -> w end) |> Enum.uniq()

      assert Enum.map(replies, fn {:ok, %{sequence: s}} -> s end) |> Enum.sort() == [1, 2, 3, 4]
    end
  end
end
