# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomSleepUntilTest do
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  # Sleeps until a time more than a year away: refused, not cut short.
  defmodule NextYear do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner} = options) do
      year = 365 * 86_400_000

      send(
        owner,
        {:slept,
         Loom.Journal.sleep_until(
           options,
           "far",
           System.system_time(:millisecond) + year + 60_000
         )}
      )

      Loom.Operation.result(envelope, :completed, %{})
    end
  end

  # Sleeps until a fixed time from the run input, then answers.
  defmodule Wake do
    @behaviour Loom.Operation
    def execute(envelope, options) do
      :ok = Loom.Journal.sleep_until(options, "wake", envelope.input["workflow"]["at"])
      Loom.Operation.result(envelope, :completed, %{"woke" => System.system_time(:millisecond)})
    end
  end

  test "sleep_until resumes after the time on a new attempt without divergence" do
    i =
      start_supervised!(
        {Loom,
         id: Loom.PostgresTestStorage.id(),
         storage: Loom.PostgresTestStorage.storage(),
         authorization: %{module: Policy, options: %{}},
         operations: %{
           {"wake", "1"} => %{module: Wake, options: %{}, effect: :read_only, journaled: true}
         }}
      )

    context = %{
      schema_version: 1,
      scope: %{application: "sdk", tenant: "t", resource: "sleep"},
      actor: %{id: "user", authority_ref: "grant"}
    }

    definition =
      Loom.Workflow.new("wake",
        definition_version: "1",
        policy_version: "1",
        limits: %{
          max_steps: 2,
          max_attempts: 2,
          max_duration_ms: 60_000,
          max_output_bytes: 4096,
          max_cost_microunits: 0
        }
      )
      |> Loom.Workflow.operation("wake", "wake", "1")

    # Far enough ahead that the step always starts before it, even under load:
    # a step starting after `at` would never sleep (one attempt, not two).
    at = System.system_time(:millisecond) + 2_000

    {:ok, %{workflow_id: run}} =
      Loom.submit(i, context, Loom.Workflow.submission(definition, "w", "w", %{"at" => at}))

    {:ok, done} = Loom.Testing.await_status(i, context, run, :completed, timeout: 10_000)
    assert hd(done.steps).output["woke"] >= at
    statuses = hd(done.steps).attempts |> Enum.sort_by(& &1.number) |> Enum.map(& &1.status)
    assert statuses == [:yielded, :completed]
  end

  test "sleep_until refuses a time more than a year away" do
    i =
      start_supervised!(
        {Loom,
         id: "sleep-year-#{System.unique_integer([:positive])}",
         storage: :ets,
         authorization: %{module: Policy, options: %{}},
         operations: %{
           {"far", "1"} => %{
             module: NextYear,
             options: %{owner: self()},
             effect: :read_only,
             journaled: true
           }
         }}
      )

    context = %{
      schema_version: 1,
      scope: %{application: "sdk", tenant: "t", resource: "sleep"},
      actor: %{id: "user", authority_ref: "grant"}
    }

    definition =
      Loom.Workflow.new("far",
        definition_version: "1",
        policy_version: "1",
        limits: %{
          max_steps: 2,
          max_attempts: 1,
          max_duration_ms: 60_000,
          max_output_bytes: 4096,
          max_cost_microunits: 0
        }
      )
      |> Loom.Workflow.operation("far", "far", "1")

    {:ok, _} = Loom.submit(i, context, Loom.Workflow.submission(definition, "f", "f", %{}))
    assert_receive {:slept, {:error, _}}, 5_000
  end
end
