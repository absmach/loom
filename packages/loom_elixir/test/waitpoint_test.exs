# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomWaitpointTest do
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  # Creates a token for its "approved" signal, reports it, then waits.
  defmodule Approval do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner} = options) do
      {:ok, token} = Loom.Journal.create_waitpoint(options, "link", "approved")
      send(owner, {:token, token, envelope.generation})

      case Loom.Journal.wait(options, "approval", "approved", 60_000) do
        {:ok, value} -> Loom.Operation.result(envelope, :completed, %{"decision" => value})
        :timeout -> Loom.Operation.result(envelope, :completed, %{"decision" => "timeout"})
      end
    end
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "waitpoints"},
    actor: %{id: "user", authority_ref: "grant"}
  }

  test "a waitpoint token resumes its step once, without credentials" do
    i =
      start_supervised!(
        {Loom,
         id: Loom.PostgresTestStorage.id(),
         storage: Loom.PostgresTestStorage.storage(),
         authorization: %{module: Policy, options: %{}},
         operations: %{
           {"approval", "1"} => %{
             module: Approval,
             options: %{owner: self()},
             effect: :read_only,
             journaled: true
           }
         }}
      )

    definition =
      Loom.Workflow.new("approval",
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
      |> Loom.Workflow.operation("approve", "approval", "1")

    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(definition, "a", "a", %{}))

    assert_receive {:token, "wp_" <> _ = token, 1}, 5_000

    Enum.find_value(1..200, fn _ ->
      {:ok, s} = Loom.get(i, @context, run)
      hd(s.steps).status == :waiting_signal or (Process.sleep(20) && nil)
    end)

    assert {:ok, _} = Loom.complete_waitpoint(i, token, %{"by" => "alice"})
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert hd(done.steps).output == %{"decision" => %{"by" => "alice"}}
    # The resumed attempt got the same token back from the journal.
    assert_receive {:token, ^token, 2}, 5_000

    # A webhook delivered again is answered as the first time; another value is not.
    assert {:ok, _} = Loom.complete_waitpoint(i, token, %{"by" => "alice"})
    assert {:error, _} = Loom.complete_waitpoint(i, token, %{"by" => "mallory"})
    assert {:error, %{code: :waitpoint_not_found}} = Loom.complete_waitpoint(i, "wp_nope", %{})
  end
end
