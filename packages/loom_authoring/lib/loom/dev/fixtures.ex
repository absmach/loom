# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dev.Fixtures do
  @moduledoc "Public SDK fixture runner. All scheduling, gates and replay belong to Loom."
  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(:gate_decision, _, %{command: %{receipt_ref: "fixture-reviewed"}}, _),
      do: :allow

    def authorize(action, _, _, _)
        when action in [
               :submit,
               :read,
               :list,
               :execute,
               :complete,
               :signal,
               :child_start,
               :repair,
               :settle_usage
             ],
        do: :allow

    def authorize(_, _, _, _), do: :deny
  end

  defmodule Operation do
    @behaviour Loom.Operation
    def execute(envelope, %{adapter: adapter}) do
      raw = envelope |> Loom.Dev.Fixtures.wire() |> adapter.result()

      outcome =
        case raw["outcome"] do
          "completed" -> :completed
          "failed" -> :failed
          "uncertain" -> :uncertain
        end

      result =
        Loom.Operation.result(envelope, outcome, Loom.Dev.Fixtures.native(raw["output"]),
          receipt_ref: raw["receipt_ref"],
          usage_microunits: 0
        )

      if progress = raw["progress"] do
        Map.put(result, :progress, %{
          candidate_digest: progress["candidate_digest"],
          progress_digest: progress["progress_digest"],
          decision:
            case progress["decision"] do
              "satisfied" -> :satisfied
              "repair" -> :repair
            end
        })
      else
        result
      end
    end
  end

  # Match the service boundary exactly: native uses :null, JSON clients use nil.
  def native(value), do: value |> Jason.encode!() |> :json.decode()
  def wire(value), do: value |> :json.encode() |> IO.iodata_to_binary() |> Jason.decode!()

  def run(definition, input, fixture, adapter, catalogue \\ Loom.Dev.contracts()) do
    context = %{
      schema_version: 1,
      scope: %{application: "authoring", tenant: "fixture", resource: "local"},
      actor: %{id: "fixture", authority_ref: "local-only"}
    }

    operations =
      Map.new(catalogue, fn contract ->
        effect =
          Enum.find(
            [:read_only, :billable, :idempotent_mutation, :uncertain_mutation],
            &(to_string(&1) == contract["effect"])
          ) || :idempotent_mutation

        {{contract["operation"], contract["version"]},
         %{
           module: Operation,
           options: %{adapter: adapter},
           effect: effect,
           reserve_microunits: contract["reserve_microunits"] || 0
         }}
      end)

    {:ok, instance} =
      Loom.start_link(
        id: "authoring-#{System.unique_integer([:positive])}",
        storage: :ets,
        authorization: %{module: Policy, options: %{}},
        operations: operations
      )

    started = System.monotonic_time(:millisecond)

    try do
      command =
        Loom.Workflow.submission(definition, "fixture-submit", "fixture-run", native(input))

      {:ok, submitted} = Loom.submit(instance, context, command)
      {:ok, ^submitted} = Loom.submit(instance, context, command)
      id = submitted.workflow_id
      gates = Enum.filter(definition.steps, &(&1.kind == :gate))
      # Drive only explicitly supplied fixture decisions through public commands.
      # The engine alone schedules work and owns loop/child state.
      drive(
        instance,
        context,
        id,
        definition,
        fixture,
        System.monotonic_time(:millisecond) + 5_000
      )

      expected =
        case fixture["expected_status"] do
          "completed" -> :completed
          "failed" -> :failed
          "suspended" -> :suspended
        end

      await = Loom.Testing.await_status(instance, context, id, expected)
      {:ok, snapshot} = Loom.get(instance, context, id)

      status_errors =
        if match?({:ok, _}, await) do
          []
        else
          for {step, index} <- Enum.with_index(snapshot.steps),
              step.status not in [:completed, :approved],
              do:
                Loom.Authoring.diagnostic(
                  :fixture_status_mismatch,
                  [:steps, index],
                  "Step did not reach the expected fixture outcome (#{step.status})."
                )
        end

      outputs = Map.new(snapshot.steps, &{&1.id, wire(&1.output)})

      errors =
        for {step, output} <- fixture["outputs"], outputs[step] != output do
          index = Enum.find_index(definition.steps, &(&1.id == step))

          Loom.Authoring.diagnostic(
            :fixture_output_mismatch,
            [:steps, index],
            "Operation output differs from the fixture assertion."
          )
        end

      schema_errors =
        Enum.flat_map(definition.steps, fn step ->
          if step.kind == :operation and
               Enum.any?(snapshot.steps, &(&1.id == step.id and &1.attempt_count > 0)) do
            contract =
              Enum.find(
                catalogue,
                &(&1["operation"] == step.operation and &1["version"] == step.operation_version)
              ) || %{}

            Loom.Authoring.Schema.check_input(outputs[step.id], contract["output_schema"], [
              :outputs,
              step.id
            ])
            |> Enum.map(
              &%{
                &1
                | code: "output_mismatch",
                  message: "Output does not match the operation contract."
              }
            )
          else
            []
          end
        end)

      Loom.Authoring.report(status_errors ++ errors ++ schema_errors,
        status: snapshot.status,
        outputs: outputs,
        submission_replay: true,
        approval_replay: gates != [],
        signal_replay: Map.get(fixture, "signals", %{}) != %{},
        attempts: Enum.sum(Enum.map(snapshot.steps, & &1.attempt_count)),
        summary: Loom.Authoring.summary(definition, catalogue),
        elapsed_ms: System.monotonic_time(:millisecond) - started
      )
    rescue
      _ ->
        Loom.Authoring.report([
          Loom.Authoring.diagnostic(
            :fixture_failed,
            [],
            "Fixture execution, expected status or approval assertion failed; inspect operation code and fixture expectations."
          )
        ])
    after
      Supervisor.stop(instance)
    end
  end

  defp drive(instance, context, id, definition, fixture, deadline) do
    case Loom.get(instance, context, id) do
      {:ok, snapshot} ->
        drive_snapshot(instance, context, id, definition, fixture, deadline, snapshot)

      # Child intent may precede its durable submission.
      {:error, %{code: :not_found}} ->
        :ok
    end
  end

  defp drive_snapshot(instance, context, id, definition, fixture, deadline, snapshot) do
    cond do
      snapshot.status in [:completed, :failed, :rejected, :cancelled, :suspended] ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        :ok

      true ->
        for step <- snapshot.steps do
          case step.status do
            :waiting_gate ->
              if step.id in Map.get(fixture, "approve_gates", []) do
                for downstream <- snapshot.steps, step.id in downstream.dependencies do
                  true = downstream.attempts == []
                end

                {:ok, decision} =
                  Loom.Workflow.decision(
                    snapshot,
                    step.id,
                    "approve-" <> step.id,
                    :approve,
                    "fixture-reviewed"
                  )

                case Loom.decide_gate(instance, context, decision) do
                  {:ok, receipt} ->
                    {:ok, ^receipt} = Loom.decide_gate(instance, context, decision)

                  {:error, %{code: :revision_conflict}} ->
                    :ok
                end
              end

            :waiting_signal ->
              if signal = get_in(fixture, ["signals", step.id]) do
                command = %{
                  schema_version: 1,
                  command_id: "signal-" <> step.id,
                  workflow_id: id,
                  expected_revision: snapshot.revision,
                  step_id: step.id,
                  signal_name: signal["name"],
                  value: native(signal["value"])
                }

                case Loom.signal(instance, context, command) do
                  {:ok, receipt} -> {:ok, ^receipt} = Loom.signal(instance, context, command)
                  {:error, %{code: :revision_conflict}} -> :ok
                end
              end

            :waiting_child ->
              child = Enum.find(definition.steps, &(&1.id == step.id))

              if is_binary(step[:child_workflow_id]) do
                drive(
                  instance,
                  context,
                  step.child_workflow_id,
                  child.definition,
                  get_in(fixture, ["children", step.id]) || %{},
                  deadline
                )
              end

            _ ->
              :ok
          end
        end

        Process.sleep(10)
        drive(instance, context, id, definition, fixture, deadline)
    end
  end
end
