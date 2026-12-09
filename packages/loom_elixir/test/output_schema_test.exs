# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomOutputSchemaTest do
  # Output validation: an operation step's `output_schema`, and a journaled call's
  # `output_schema:` option.
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  # Returns the outputs queued for it, one per attempt.
  defmodule Model do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner}) do
      send(owner, {:attempt, envelope.workflow_id, envelope.attempt_id})
      [output | rest] = :persistent_term.get(:loom_schema_outputs)
      :persistent_term.put(:loom_schema_outputs, rest ++ [output])
      Loom.Operation.result(envelope, :completed, output, receipt_ref: "r")
    end
  end

  # A journaled agent whose model call has an output_schema. In "ask-again" mode
  # a refused answer is asked for again under another key; in "fail" mode the
  # step fails and its retry runs the call again.
  defmodule Agent do
    @behaviour Loom.Operation
    @schema %{
      "type" => "object",
      "required" => ["answer"],
      "properties" => %{"answer" => %{"type" => "string"}}
    }
    def execute(envelope, %{owner: owner} = options) do
      model = fn key ->
        Loom.Journal.step(
          options,
          key,
          :read_only,
          :null,
          fn ->
            [answer | rest] = :persistent_term.get(:loom_schema_answers)
            :persistent_term.put(:loom_schema_answers, rest)
            send(owner, {:model, key, answer})
            {:ok, answer}
          end,
          output_schema: @schema
        )
      end

      mode = envelope.input["workflow"]["mode"]

      if mode == "bad-schema",
        do: bad_schema(envelope, options, owner),
        else: answer(envelope, mode, model, owner)
    end

    defp bad_schema(envelope, options, owner) do
      bad =
        Loom.Journal.step(options, "bad", :read_only, :null, fn -> {:ok, 1} end,
          output_schema: %{"type" => "colour"}
        )

      send(owner, {:bad, bad})
      Loom.Operation.result(envelope, :completed, %{})
    end

    defp answer(envelope, mode, model, owner) do
      case {mode, model.("answer")} do
        {_, {:ok, good}} ->
          Loom.Operation.result(envelope, :completed, good)

        {"ask-again", {:error, %{"reason" => "output_schema_mismatch"} = refused}} ->
          send(owner, {:refused, refused})
          {:ok, good} = model.("answer#2")
          Loom.Operation.result(envelope, :completed, good)

        {"fail", {:error, refused}} ->
          Loom.Operation.result(envelope, :failed, refused)
      end
    end
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "schema"},
    actor: %{id: "user", authority_ref: "grant"}
  }

  @limits %{
    max_steps: 4,
    max_attempts: 4,
    max_duration_ms: 60_000,
    max_output_bytes: 4096,
    max_cost_microunits: 0
  }

  @answer %{
    "type" => "object",
    "required" => ["answer"],
    "properties" => %{"answer" => %{"type" => "string"}},
    "additionalProperties" => false
  }

  setup do
    on_exit(fn ->
      :persistent_term.erase(:loom_schema_outputs)
      :persistent_term.erase(:loom_schema_answers)
    end)

    i =
      start_supervised!(
        {Loom,
         id: Loom.PostgresTestStorage.id(),
         storage: Loom.PostgresTestStorage.storage(),
         authorization: %{module: Policy, options: %{}},
         operations: %{
           {"model", "1"} => %{module: Model, options: %{owner: self()}, effect: :read_only},
           {"agent", "1"} => %{
             module: Agent,
             options: %{owner: self()},
             effect: :read_only,
             journaled: true
           }
         }}
      )

    %{i: i}
  end

  defp definition(step_options) do
    Loom.Workflow.new("schema", definition_version: "1", policy_version: "1", limits: @limits)
    |> Loom.Workflow.operation("model", "model", "1", step_options)
  end

  defp agent(mode, retry \\ nil) do
    options = if retry, do: [retry: retry], else: []

    Loom.Workflow.new("agent", definition_version: "1", policy_version: "1", limits: @limits)
    |> Loom.Workflow.operation("agent", "agent", "1", options)
    |> then(&{&1, %{"mode" => mode}})
  end

  defp submit(i, {definition, input}, id) do
    Loom.submit(i, @context, Loom.Workflow.submission(definition, id, id, input))
  end

  defp submit(i, definition, id), do: submit(i, {definition, %{}}, id)

  test "a malformed output fails the attempt and the step's retry gets a valid one", %{i: i} do
    :persistent_term.put(:loom_schema_outputs, [%{"answer" => 42}, %{"answer" => "yes"}])

    {:ok, %{workflow_id: run}} =
      submit(
        i,
        definition(output_schema: @answer, retry: %{max_attempts: 3, initial_delay_ms: 10}),
        "retried"
      )

    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    [step] = done.steps
    assert step.attempt_count == 2 and step.output == %{"answer" => "yes"}
    [first, _] = Enum.sort_by(step.attempts, & &1.number)
    assert first.status == :failed
  end

  test "without a retry the step fails with where the output went wrong", %{i: i} do
    :persistent_term.put(:loom_schema_outputs, [%{"answer" => "yes", "extra" => 1}])
    {:ok, %{workflow_id: run}} = submit(i, definition(output_schema: @answer), "final")
    {:ok, failed} = Loom.Testing.await_status(i, @context, run, :failed, timeout: 10_000)

    assert hd(failed.steps).output == %{
             "reason" => "output_schema_mismatch",
             "path" => ["extra"],
             "error" => "unknown_property"
           }

    assert {:error,
            %{
              code: :invalid_input,
              reason: :unsupported_keyword,
              path: [:steps, 0, :output_schema, "$ref"]
            }} =
             submit(i, definition(output_schema: %{"$ref" => "#/x"}), "bad-schema")
  end

  test "a journaled call's refused answer is the code's to handle", %{i: i} do
    :persistent_term.put(:loom_schema_answers, [%{"answer" => 1}, %{"answer" => "ok"}])
    {:ok, %{workflow_id: run}} = submit(i, agent("ask-again"), "ask")
    assert_receive {:refused, %{"path" => ["answer"], "output" => %{"answer" => 1}}}, 5_000
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert hd(done.steps).output == %{"answer" => "ok"}

    {:ok, %{entries: entries}} = Loom.journal(i, @context, run, "agent")
    assert %{status: :failed} = Enum.find(entries, &(&1.key == "answer"))
    assert %{status: :completed} = Enum.find(entries, &(&1.key == "answer#2"))
  end

  test "a later attempt of the step runs a refused call again", %{i: i} do
    :persistent_term.put(:loom_schema_answers, [%{"no" => true}, %{"answer" => "second"}])

    {:ok, %{workflow_id: run}} =
      submit(i, agent("fail", %{max_attempts: 3, initial_delay_ms: 10}), "again")

    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert hd(done.steps).output == %{"answer" => "second"}
    assert_received {:model, "answer", %{"no" => true}}
    assert_received {:model, "answer", %{"answer" => "second"}}
  end

  test "a journaled call's schema is checked before it runs", %{i: i} do
    :persistent_term.put(:loom_schema_answers, [%{"answer" => "fine"}])
    {:ok, %{workflow_id: run}} = submit(i, agent("bad-schema"), "bad")
    assert_receive {:bad, {:error, %{code: :invalid_output_schema}}}, 5_000
    {:ok, _} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
  end
end
