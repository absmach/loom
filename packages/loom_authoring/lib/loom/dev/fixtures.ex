defmodule Loom.Dev.Fixtures do
  @moduledoc "Public SDK fixture runner. All scheduling, gates and replay belong to Loom."
  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(:gate_decision, _, %{command: %{receipt_ref: "fixture-reviewed"}}, _),
      do: :allow

    def authorize(action, _, _, _) when action in [:submit, :read, :list, :execute, :complete],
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

      Loom.Operation.result(envelope, outcome, Loom.Dev.Fixtures.native(raw["output"]),
        receipt_ref: raw["receipt_ref"],
        usage_microunits: 0
      )
    end
  end

  # Match the service boundary exactly: native uses :null, JSON clients use nil.
  def native(value), do: value |> Jason.encode!() |> :json.decode()
  def wire(value), do: value |> :json.encode() |> IO.iodata_to_binary() |> Jason.decode!()

  def run(definition, input, fixture, adapter) do
    context = %{
      schema_version: 1,
      scope: %{application: "authoring", tenant: "fixture", resource: "local"},
      actor: %{id: "fixture", authority_ref: "local-only"}
    }

    operations =
      Map.new(AuthoringWorker.Contracts.all(), fn {key, _} ->
        {key, %{module: Operation, options: %{adapter: adapter}, effect: :idempotent_mutation}}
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

      for gate <- gates do
        true = gate.id in fixture["approve_gates"]
        {:ok, waiting} = Loom.Testing.await_status(instance, context, id, :waiting_for_approval)
        # Downstream work must not have started before the fixture decision.
        for step <- definition.steps, gate.id in step.dependencies do
          snapshot_step = Enum.find(waiting.steps, &(&1.id == step.id))
          true = snapshot_step.attempts == []
        end

        {:ok, decision} =
          Loom.Workflow.decision(
            waiting,
            gate.id,
            "approve-" <> gate.id,
            :approve,
            "fixture-reviewed"
          )

        {:ok, receipt} = Loom.decide_gate(instance, context, decision)
        {:ok, ^receipt} = Loom.decide_gate(instance, context, decision)
      end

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

      outputs =
        Map.new(
          for step <- snapshot.steps, attempt <- step.attempts do
            {:ok, evidence} = Loom.attempt(instance, context, id, step.id, attempt.attempt_id)
            {step.id, wire(evidence.output)}
          end
        )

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
          if Map.has_key?(outputs, step.id) and step.kind == :operation do
            contract = AuthoringWorker.Contracts.all()[{step.operation, step.operation_version}]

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
end
