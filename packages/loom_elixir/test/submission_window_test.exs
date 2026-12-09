# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomSubmissionWindowTest do
  # `idempotency_window_ms`: a command ID deduplicates only for the window after
  # its run was created, then the same command starts a new run.
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  @limits %{
    max_steps: 4,
    max_attempts: 1,
    max_duration_ms: 600_000,
    max_output_bytes: 4096,
    max_cost_microunits: 0
  }

  defp start(storage) do
    start_supervised!(
      {Loom,
       id: Loom.PostgresTestStorage.id(),
       storage: storage,
       authorization: %{module: Policy, options: %{}},
       operations: %{}}
    )
  end

  defp context,
    do: %{
      schema_version: 1,
      scope: %{application: "sdk", tenant: "t", resource: Loom.PostgresTestStorage.id()},
      actor: %{id: "user", authority_ref: "grant"}
    }

  # Waits for a signal that never comes, so every run stays active.
  defp definition,
    do:
      Loom.Workflow.new("windowed", definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.wait("hold", "never", 500_000)

  defp submit(i, ctx, command_id, input, window) do
    options = if window, do: [idempotency_window_ms: window], else: []
    command = Loom.Workflow.submission(definition(), command_id, command_id, input, options)

    case Loom.submit(i, ctx, command) do
      {:ok, %{workflow_id: run}} -> run
      error -> error
    end
  end

  describe "with a virtual clock" do
    setup do
      Loom.Clock.virtual()
      on_exit(fn -> :loom_clock.virtual(false) end)
      :ok
    end

    test "the same command returns its run across a bucket boundary and starts a new one after" do
      i = start(:ets)
      ctx = context()
      window = 60_000
      # The virtual clock keeps running at real speed: leave margins around instants.
      to = fn at -> {:ok, _} = Loom.Clock.advance(at - Loom.Clock.status().now_unix_ms) end
      bucket = fn at -> div(at, window) end

      # Shortly before a window-sized boundary...
      now = Loom.Clock.status().now_unix_ms
      target = now - rem(now, window) + window - 300
      # Already past that instant (the clock only moves forward): the next boundary.
      to.(if target <= now + 100, do: target + window, else: target)
      first = submit(i, ctx, "order-1", %{"n" => 1}, window)
      {:ok, run} = Loom.get(i, ctx, first)
      assert run.idempotency_expires_at_unix_ms == run.created_at_unix_ms + window

      # ...and just after it: the earlier bucket's run is found.
      to.(run.created_at_unix_ms + 600)
      assert bucket.(Loom.Clock.status().now_unix_ms) == bucket.(run.created_at_unix_ms) + 1
      assert submit(i, ctx, "order-1", %{"n" => 1}, window) == first

      # A changed command within the window still conflicts.
      assert {:error, %{code: :idempotency_conflict}} =
               submit(i, ctx, "order-1", %{"n" => 2}, window)

      # Late in the window, then just after it.
      to.(run.created_at_unix_ms + window - 300)
      assert submit(i, ctx, "order-1", %{"n" => 1}, window) == first
      to.(run.created_at_unix_ms + window + 300)
      second = submit(i, ctx, "order-1", %{"n" => 1}, window)
      assert is_binary(second) and second != first

      # The new run has its own window.
      {:ok, %{created_at_unix_ms: created}} = Loom.get(i, ctx, second)
      to.(created + window - 300)
      assert submit(i, ctx, "order-1", %{"n" => 1}, window) == second

      # After its window another input is a new run, not a conflict.
      to.(created + window + 300)
      third = submit(i, ctx, "order-1", %{"n" => 2}, window)
      assert third not in [first, second]
      assert {:ok, %{status: :running}} = Loom.get(i, ctx, first)

      # Without a window the command ID deduplicates for good, apart from windowed ones.
      plain = submit(i, ctx, "order-1", %{"n" => 1}, nil)
      assert plain not in [first, second, third]
      {:ok, _} = Loom.Clock.advance(10 * window)
      assert submit(i, ctx, "order-1", %{"n" => 1}, nil) == plain
      {:ok, %{idempotency_expires_at_unix_ms: :null}} = Loom.get(i, ctx, plain)
    end
  end

  test "a short window expires in real time, on any storage" do
    i = start(Loom.PostgresTestStorage.storage())
    ctx = context()
    first = submit(i, ctx, "job", %{}, 1000)
    assert submit(i, ctx, "job", %{}, 1000) == first
    {:ok, run} = Loom.get(i, ctx, first)

    Process.sleep(
      max(run.idempotency_expires_at_unix_ms - System.system_time(:millisecond), 0) + 50
    )

    second = submit(i, ctx, "job", %{}, 1000)
    assert is_binary(second) and second != first
    assert submit(i, ctx, "job", %{}, 1000) == second

    {:ok, %{workflows: listed}} = Loom.list(i, ctx, [])
    assert Enum.sort(Enum.map(listed, & &1.workflow_id)) == Enum.sort([first, second])
    assert Enum.all?(listed, &is_integer(&1.idempotency_expires_at_unix_ms))

    assert {:error, %{code: :invalid_input}} = submit(i, ctx, "bad", %{}, 999)
  end
end
