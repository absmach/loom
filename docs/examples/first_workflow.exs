# From packages/loom_elixir: mix run ../../docs/examples/first_workflow.exs
# Disposable, in-process tutorial: explicit ETS, no providers or external effects.
defmodule LoomTutorial.Operation do
  @behaviour Loom.Operation

  @impl true
  def execute(%{operation: "tutorial.trim"} = envelope, _options) do
    text = String.trim(envelope.input["workflow"]["text"])
    Loom.Operation.result(envelope, :completed, %{"text" => text})
  end

  def execute(%{operation: "tutorial.uppercase"} = envelope, _options) do
    text = envelope.input["dependencies"]["trim"]["text"]
    Loom.Operation.result(envelope, :completed, %{"text" => String.upcase(text)})
  end
end

defmodule LoomTutorial.Policy do
  @behaviour Loom.Authorization

  # This fixed local identity is only for the tutorial. Production hosts resolve
  # current permissions and verify genuine, exactly bound approval receipts.
  @impl true
  def authorize(
        action,
        %{
          scope: %{application: "tutorial", tenant: "local", resource: "text"},
          actor: %{id: "reader", authority_ref: "tutorial-only"}
        },
        resource,
        _options
      ) do
    case {action, resource} do
      {:gate_decision, %{command: %{receipt_ref: "tutorial-approval"}}} -> :allow
      {:gate_decision, _} -> :deny
      {action, _} when action in [:submit, :read, :list, :execute, :complete] -> :allow
      _ -> :deny
    end
  end

  def authorize(_, _, _, _), do: :deny
end

entry = %{module: LoomTutorial.Operation, options: %{}, effect: :read_only}

{:ok, instance} =
  Loom.start_link(
    id: "first-workflow-tutorial",
    storage: :ets,
    authorization: %{module: LoomTutorial.Policy, options: %{}},
    operations: %{
      {"tutorial.trim", "1"} => entry,
      {"tutorial.uppercase", "1"} => entry
    }
  )

try do
  context = %{
    schema_version: 1,
    scope: %{application: "tutorial", tenant: "local", resource: "text"},
    actor: %{id: "reader", authority_ref: "tutorial-only"}
  }

  workflow =
    Loom.Workflow.new("first-workflow",
      definition_version: "1",
      policy_version: "1",
      limits: %{
        max_steps: 4,
        max_attempts: 1,
        max_duration_ms: 60_000,
        max_output_bytes: 4096,
        max_cost_microunits: 0
      }
    )
    |> Loom.Workflow.operation("trim", "tutorial.trim", "1")
    |> Loom.Workflow.operation("uppercase", "tutorial.uppercase", "1", dependencies: ["trim"])
    |> Loom.Workflow.gate("accept", "tutorial.accept", dependencies: ["uppercase"])

  {:ok, _} = Loom.Workflow.validate(workflow)
  submission = Loom.Workflow.submission(workflow, "submit-1", "text-1", %{"text" => " hello "})
  {:ok, submitted} = Loom.submit(instance, context, submission)
  {:ok, ^submitted} = Loom.submit(instance, context, submission)

  {:ok, waiting} =
    Loom.Testing.await_status(instance, context, submitted.workflow_id, :waiting_for_approval)

  {:ok, decision} =
    Loom.Workflow.decision(waiting, "accept", "approve-1", :approve, "tutorial-approval")

  {:ok, approved} = Loom.decide_gate(instance, context, decision)
  {:ok, ^approved} = Loom.decide_gate(instance, context, decision)

  {:ok, completed} =
    Loom.Testing.await_status(instance, context, submitted.workflow_id, :completed)

  step = Enum.find(completed.steps, &(&1.id == "uppercase"))
  [attempt] = step.attempts

  {:ok, %{output: %{"text" => "HELLO"}}} =
    Loom.attempt(instance, context, submitted.workflow_id, "uppercase", attempt.attempt_id)

  IO.puts("Completed #{completed.workflow_id}: HELLO (submission and approval replay verified)")
after
  Supervisor.stop(instance)
end
