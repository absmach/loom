# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomSignalSchemaTest do
  # Waits and inboxes declare what they accept: a malformed signal or message is
  # refused at the API and never reaches the step.
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  @approval %{
    "type" => "object",
    "required" => ["approved"],
    "properties" => %{"approved" => %{"type" => "boolean"}}
  }

  # Waits in code for an approval with a schema, then reads a message.
  defmodule Agent do
    @behaviour Loom.Operation
    def execute(envelope, %{schema: schema} = options) do
      case envelope.input["workflow"]["mode"] do
        "bad-schema" ->
          {:error, %{code: code}} =
            Loom.Journal.wait(options, "approval", "approved", 60_000, schema: %{"type" => 7})

          Loom.Operation.result(envelope, :completed, %{"refused" => Atom.to_string(code)})

        _ ->
          {:ok, decision} =
            Loom.Journal.wait(options, "approval", "approved", 600_000, schema: schema)

          {:ok, message} = Loom.Journal.receive_message(options, "note", 600_000)

          Loom.Operation.result(envelope, :completed, %{
            "decision" => decision,
            "note" => message["value"]
          })
      end
    end
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "signals"},
    actor: %{id: "ops", authority_ref: "grant"}
  }

  @limits %{
    max_steps: 4,
    max_attempts: 2,
    max_duration_ms: 3_600_000,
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
           {"agent", "1"} => %{
             module: Agent,
             options: %{schema: @approval},
             effect: :read_only,
             journaled: true
           }
         }}
      )

    %{i: i}
  end

  defp submit(i, d, id, input \\ %{}) do
    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, id, id, input))

    run
  end

  defp waiting(i, run, step) do
    Enum.find_value(1..400, fn _ ->
      {:ok, s} = Loom.get(i, @context, run)
      Enum.find(s.steps, &(&1.id == step)).status == :waiting_signal || (Process.sleep(25) && nil)
    end) || flunk("#{step} never waited")
  end

  defp signal(i, run, step, value) do
    {:ok, s} = Loom.get(i, @context, run)

    Loom.signal(i, @context, %{
      schema_version: 1,
      command_id: "s-#{System.unique_integer([:positive])}",
      workflow_id: run,
      expected_revision: s.revision,
      step_id: step,
      signal_name: "approved",
      value: value
    })
  end

  defp message(i, run, value) do
    Loom.send_message(i, @context, %{
      schema_version: 1,
      workflow_id: run,
      message_id: "m-#{System.unique_integer([:positive])}",
      value: value
    })
  end

  test "a wait step refuses a signal its schema does not accept", %{i: i} do
    d =
      Loom.Workflow.new("definition-wait",
        definition_version: "1",
        policy_version: "1",
        limits: @limits
      )
      |> Loom.Workflow.wait("approval", "approved", 600_000, [], signal_schema: @approval)

    run = submit(i, d, "definition")
    waiting(i, run, "approval")

    assert {:error, %{code: :signal_schema_mismatch}} =
             signal(i, run, "approval", %{"approved" => "yes"})

    assert {:error, %{code: :signal_schema_mismatch}} = signal(i, run, "approval", %{})
    waiting(i, run, "approval")
    assert {:ok, _} = signal(i, run, "approval", %{"approved" => true})
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert hd(done.steps).output == %{"approved" => true}
  end

  test "a wait in code and the run's inbox check their schemas", %{i: i} do
    d =
      Loom.Workflow.new("code-wait",
        definition_version: "1",
        policy_version: "1",
        limits: @limits,
        message_schema: %{"type" => "string", "maxLength" => 20}
      )
      |> Loom.Workflow.operation("agent", "agent", "1")

    run = submit(i, d, "code")
    waiting(i, run, "agent")

    assert {:error, %{code: :signal_schema_mismatch}} =
             signal(i, run, "agent", %{"approved" => 1})

    assert {:error, %{code: :message_schema_mismatch}} = message(i, run, %{"not" => "a string"})

    assert {:error, %{code: :message_schema_mismatch}} =
             message(i, run, String.duplicate("x", 21))

    assert {:ok, _} = signal(i, run, "agent", %{"approved" => false})
    assert {:ok, _} = message(i, run, "ship it")
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert hd(done.steps).output == %{"decision" => %{"approved" => false}, "note" => "ship it"}

    {:ok, %{entries: entries}} = Loom.journal(i, @context, run, "agent")
    assert %{status: :completed} = Enum.find(entries, &(&1.key == "approval"))
  end

  test "malformed schemas are refused where they are declared", %{i: i} do
    bad_wait =
      Loom.Workflow.new("bad-wait", definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.wait("approval", "approved", 600_000, [], signal_schema: %{"type" => 7})

    assert {:error, %{code: :invalid_input, path: [:steps, 0, :signal_schema | _]}} =
             Loom.submit(i, @context, Loom.Workflow.submission(bad_wait, "bw", "bw", %{}))

    bad_inbox =
      Loom.Workflow.new("bad-inbox",
        definition_version: "1",
        policy_version: "1",
        limits: @limits,
        message_schema: %{"pattern" => "x"}
      )
      |> Loom.Workflow.sleep("nap", 10)

    assert {:error, %{code: :invalid_input, path: [:message_schema | _]}} =
             Loom.submit(i, @context, Loom.Workflow.submission(bad_inbox, "bi", "bi", %{}))

    d =
      Loom.Workflow.new("bad-code", definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.operation("agent", "agent", "1")

    run = submit(i, d, "bad-code", %{"mode" => "bad-schema"})
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert hd(done.steps).output == %{"refused" => "invalid_signal_schema"}
  end
end
