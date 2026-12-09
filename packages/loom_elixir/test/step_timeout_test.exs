# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomStepTimeoutTest do
  # A step's timeout_ms bounds each attempt from dispatch.
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  defmodule SlowRead do
    @behaviour Loom.Operation
    def execute(envelope, _) do
      Process.sleep(5_000)
      Loom.Operation.result(envelope, :completed, %{})
    end
  end

  # A journaled model call that hangs on the first attempt only.
  defmodule SlowModel do
    @behaviour Loom.Operation
    def execute(envelope, options) do
      {:ok, answer} =
        Loom.Journal.step(options, "model", :billable, fn ->
          if envelope.generation == 1, do: Process.sleep(5_000)
          {:ok, %{"answer" => 42}}
        end)

      Loom.Operation.result(envelope, :completed, answer)
    end
  end

  defmodule Never do
    def execute(_, _), do: raise("remote dispatch ran locally")
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "timeouts"},
    actor: %{id: "user", authority_ref: "grant"}
  }

  setup do
    i =
      start_supervised!(
        {Loom,
         id: Loom.PostgresTestStorage.id(),
         storage: Loom.PostgresTestStorage.storage(),
         authorization: %{module: Policy, options: %{}},
         remote: %{max_outstanding: 4, recovery: :explicit},
         operations: %{
           {"slow.read", "1"} => %{module: SlowRead, options: %{}, effect: :read_only},
           {"slow.model", "1"} => %{
             module: SlowModel,
             options: %{},
             effect: :billable,
             journaled: true
           },
           {"remote.op", "1"} => %{
             module: Never,
             options: %{},
             effect: :read_only,
             dispatch: :remote
           }
         }}
      )

    %{i: i}
  end

  defp run(i, id, operation) do
    definition =
      Loom.Workflow.new(id,
        definition_version: "1",
        policy_version: "1",
        limits: %{
          max_steps: 4,
          max_attempts: 2,
          max_duration_ms: 60_000,
          max_output_bytes: 4096,
          max_cost_microunits: 0
        }
      )
      |> Loom.Workflow.operation("step", operation, "1", timeout_ms: 300)

    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(definition, id, id, %{}))

    run
  end

  test "a local read that outlives its timeout fails with step_timeout", %{i: i} do
    started = System.monotonic_time(:millisecond)
    run = run(i, "read", "slow.read")
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :failed, timeout: 4_000)
    assert System.monotonic_time(:millisecond) - started < 4_000
    assert hd(done.steps).output == %{"reason" => "step_timeout"}
  end

  test "a timed-out journaled model call is recovered by the next attempt", %{i: i} do
    run = run(i, "model", "slow.model")
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 4_000)
    assert hd(done.steps).output == %{"answer" => 42}
    [first, _] = Enum.sort_by(hd(done.steps).attempts, & &1.number)
    assert first.retry.reason == :worker_lost
  end

  test "a remote attempt no worker claims in time fails as not started", %{i: i} do
    run = run(i, "remote", "remote.op")
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :failed, timeout: 4_000)
    assert hd(done.steps).output == %{"reason" => "not_started"}
  end
end
