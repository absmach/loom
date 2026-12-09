# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomDelayedSubmissionTest do
  # A submission with `start_at_unix_ms` or `delay_ms` is held until then and
  # goes through admission at its start time.
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  defmodule Work do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner}) do
      send(owner, {:ran, envelope.workflow_id})
      Loom.Operation.result(envelope, :completed, %{}, receipt_ref: "r")
    end
  end

  @limits %{
    max_steps: 4,
    max_attempts: 1,
    max_duration_ms: 600_000,
    max_output_bytes: 4096,
    max_cost_microunits: 0
  }

  defp spec(storage),
    do: [
      id: Loom.PostgresTestStorage.id(),
      storage: storage,
      authorization: %{module: Policy, options: %{}},
      operations: %{
        {"work", "1"} => %{module: Work, options: %{owner: self()}, effect: :read_only}
      }
    ]

  defp start(spec), do: start_supervised!(Supervisor.child_spec({Loom, spec}, id: :delayed))

  defp context,
    do: %{
      schema_version: 1,
      scope: %{application: "sdk", tenant: "t", resource: Loom.PostgresTestStorage.id()},
      actor: %{id: "user", authority_ref: "grant"}
    }

  defp definition(name \\ "later") do
    Loom.Workflow.new(name, definition_version: "1", policy_version: "1", limits: @limits)
    |> Loom.Workflow.operation("work", "work", "1")
  end

  defp submit(i, ctx, id, options, d \\ definition()) do
    Loom.submit(i, ctx, Loom.Workflow.submission(d, id, id, %{}, options))
  end

  defp run!(i, ctx, id, options, d \\ definition()) do
    {:ok, %{workflow_id: run}} = submit(i, ctx, id, options, d)
    run
  end

  defp get(i, ctx, run) do
    {:ok, s} = Loom.get(i, ctx, run)
    s
  end

  describe "with a virtual clock" do
    setup do
      Loom.Clock.virtual()
      on_exit(fn -> :loom_clock.virtual(false) end)
      %{i: start(spec(:ets)), ctx: context()}
    end

    test "a delayed run waits held, then starts at its time with a fresh deadline", c do
      run = run!(c.i, c.ctx, "d1", delay_ms: 60_000)
      held = get(c.i, c.ctx, run)
      assert held.status == :held
      assert held.start_at_unix_ms == held.created_at_unix_ms + 60_000
      assert {:ok, %{workflows: [%{workflow_id: ^run}]}} = Loom.list(c.i, c.ctx, status: :held)

      # The same command returns the same waiting run.
      assert run!(c.i, c.ctx, "d1", delay_ms: 60_000) == run

      {:ok, _} = Loom.Clock.advance(55_000)
      refute_receive {:ran, ^run}, 1_500
      assert get(c.i, c.ctx, run).status == :held

      {:ok, _} = Loom.Clock.advance(6_000)
      assert_receive {:ran, ^run}, 5_000
      {:ok, done} = Loom.Testing.await_status(c.i, c.ctx, run, :completed, timeout: 10_000)
      # The deadline counts from the start, not from the submission.
      assert done.deadline_unix_ms >= done.start_at_unix_ms + 600_000
    end

    test "a start time already past runs now; a cancelled delayed run never runs", c do
      now = Loom.Clock.status().now_unix_ms
      past = run!(c.i, c.ctx, "past", start_at_unix_ms: now - 1)
      assert_receive {:ran, ^past}, 5_000

      later = run!(c.i, c.ctx, "later", start_at_unix_ms: now + 30_000)
      s = get(c.i, c.ctx, later)
      assert s.status == :held and s.start_at_unix_ms == now + 30_000
      {:ok, _} = Loom.cancel(c.i, c.ctx, Loom.Workflow.cancellation(s, "stop", "not needed"))
      assert get(c.i, c.ctx, later).status == :cancelled

      {:ok, _} = Loom.Clock.advance(31_000)
      refute_receive {:ran, ^later}, 1_500
      assert get(c.i, c.ctx, later).status == :cancelled
    end

    test "a run due while its definition is paused waits for the pause", c do
      run = run!(c.i, c.ctx, "paused", delay_ms: 10_000)
      {:ok, p} = Loom.definition_pause(c.i, c.ctx, "later")

      {:ok, _} =
        Loom.set_definition_pause(c.i, c.ctx, %{
          schema_version: 1,
          command_id: "pause",
          name: "later",
          expected_revision: p.revision,
          paused: true,
          reason: "maintenance"
        })

      {:ok, _} = Loom.Clock.advance(11_000)
      refute_receive {:ran, ^run}, 1_500
      s = get(c.i, c.ctx, run)
      assert s.status == :held
      {:ok, %{held_count: 1}} = Loom.definition_pause(c.i, c.ctx, "later")

      {:ok, p} = Loom.definition_pause(c.i, c.ctx, "later")

      {:ok, _} =
        Loom.set_definition_pause(c.i, c.ctx, %{
          schema_version: 1,
          command_id: "resume",
          name: "later",
          expected_revision: p.revision,
          paused: false,
          reason: "done"
        })

      assert_receive {:ran, ^run}, 5_000
    end

    test "a run due while its flow key is busy queues behind it", c do
      d =
        Loom.Workflow.new("single",
          definition_version: "1",
          policy_version: "1",
          limits: @limits,
          flow: Loom.Workflow.flow([], max_running: 1)
        )
        |> Loom.Workflow.wait("hold", "go", 600_000)

      first = run!(c.i, c.ctx, "first", [], d)
      later = run!(c.i, c.ctx, "second", [delay_ms: 10_000], d)
      {:ok, _} = Loom.Testing.await_status(c.i, c.ctx, first, :running, timeout: 5_000)

      {:ok, _} = Loom.Clock.advance(11_000)

      # Released into its flow key's queue: still held, no longer by the delay.
      Enum.find_value(1..200, fn _ ->
        {:ok, %{events: events}} = Loom.events(c.i, c.ctx, later)
        Enum.any?(events, &(&1.type == "workflow_released")) || (Process.sleep(25) && nil)
      end) || flunk("the delayed run was not released")

      assert %{status: :held, start_at_unix_ms: at} = get(c.i, c.ctx, later)
      assert is_integer(at)
      refute_receive {:ran, ^later}, 300

      # The first run ends; the delayed one takes its place.
      {:ok, s} = Loom.get(c.i, c.ctx, first)
      {:ok, _} = Loom.cancel(c.i, c.ctx, Loom.Workflow.cancellation(s, "end", "end"))
      {:ok, _} = Loom.Testing.await_status(c.i, c.ctx, later, :running, timeout: 10_000)
    end

    test "submissions are checked, and a TTL counts from the start time", c do
      now = Loom.Clock.status().now_unix_ms

      assert {:error, %{code: :invalid_input}} =
               submit(c.i, c.ctx, "both", start_at_unix_ms: now + 1000, delay_ms: 1000)

      assert {:error, %{code: :invalid_input}} = submit(c.i, c.ctx, "zero", delay_ms: 0)

      assert {:error, %{code: :invalid_input}} =
               submit(c.i, c.ctx, "far", delay_ms: 31_536_000_001)

      run = run!(c.i, c.ctx, "ttl", delay_ms: 60_000, ttl_ms: 5_000)
      s = get(c.i, c.ctx, run)
      assert s.expires_at_unix_ms == s.start_at_unix_ms + 5_000
    end
  end

  @tag :postgres
  test "a delayed run survives a restart and starts when due" do
    spec = spec(Loom.PostgresTestStorage.storage())
    i = start(spec)
    ctx = context()
    run = run!(i, ctx, "restart", delay_ms: 2_000)
    assert get(i, ctx, run).status == :held

    :ok = stop_supervised(:delayed)
    i = start(spec)
    assert get(i, ctx, run).status == :held
    refute_received {:ran, ^run}

    assert_receive {:ran, ^run}, 10_000
    {:ok, _} = Loom.Testing.await_status(i, ctx, run, :completed, timeout: 10_000)
  end
end
