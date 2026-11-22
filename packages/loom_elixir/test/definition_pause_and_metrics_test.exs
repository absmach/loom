defmodule LoomDefinitionPauseAndMetricsTest do
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, %{actor: %{authority_ref: "grant"}}, _, _), do: :allow
    def authorize(_, _, _, _), do: :deny
  end

  defmodule Operation do
    @behaviour Loom.Operation
    def execute(envelope, _),
      do: Loom.Operation.result(envelope, :completed, %{"ok" => true})
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "pause"},
    actor: %{id: "user", authority_ref: "grant"}
  }

  setup do
    entry = %{module: Operation, options: %{}, effect: :read_only}

    i =
      start_supervised!(
        {Loom,
         id: Loom.PostgresTestStorage.id(),
         storage: Loom.PostgresTestStorage.storage(),
         authorization: %{module: Policy, options: %{}},
         operations: %{{"fixture.draft", "1"} => entry, {"fixture.review", "1"} => entry}}
      )

    %{i: i}
  end

  defp simple(name) do
    Loom.Workflow.new(name,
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
    |> Loom.Workflow.operation("draft", "fixture.draft", "1")
  end

  defp submit(i, definition, id),
    do: Loom.submit(i, @context, Loom.Workflow.submission(definition, id, id, %{}))

  defp pause(i, name, command_id, paused) do
    {:ok, current} = Loom.definition_pause(i, @context, name)

    Loom.set_definition_pause(i, @context, %{
      command_id: command_id,
      name: name,
      expected_revision: current.revision,
      paused: paused,
      reason: "maintenance"
    })
  end

  test "pausing one definition rejects its new runs while others and admitted runs continue",
       %{i: i} do
    assert {:ok, %{paused: false, revision: 0}} = Loom.definition_pause(i, @context, "billing")

    # An admitted run waits at its approval gate across the pause.
    {:ok, %{workflow_id: admitted}} =
      Loom.submit(
        i,
        @context,
        Loom.Workflow.submission(Loom.Testing.fixture(), "before", "before", %{})
      )

    {:ok, _} = Loom.Testing.await_status(i, @context, admitted, :waiting_for_approval)

    assert {:ok, receipt} = pause(i, "draft-review", "pause-1", true)
    assert receipt.paused and receipt.previous_paused == false and receipt.revision == 1

    assert {:error, %{code: :definition_paused}} =
             Loom.submit(
               i,
               @context,
               Loom.Workflow.submission(Loom.Testing.fixture(), "during", "during", %{})
             )

    assert {:ok, %{workflow_id: other}} = submit(i, simple("billing"), "other")
    assert {:ok, _} = Loom.Testing.await_status(i, @context, other, :completed)
    assert {:ok, %{status: :waiting_for_approval}} = Loom.get(i, @context, admitted)

    # Exact replay returns the receipt; a stale revision is rejected.
    assert {:ok, ^receipt} =
             Loom.set_definition_pause(i, @context, %{
               command_id: "pause-1",
               name: "draft-review",
               expected_revision: 0,
               paused: true,
               reason: "maintenance"
             })

    assert {:error, %{code: :stale_revision}} =
             Loom.set_definition_pause(i, @context, %{
               command_id: "late",
               name: "draft-review",
               expected_revision: 0,
               paused: false,
               reason: "resume"
             })

    assert {:ok, %{paused: false, revision: 2}} = pause(i, "draft-review", "resume-1", false)

    assert {:ok, _} =
             Loom.submit(
               i,
               @context,
               Loom.Workflow.submission(Loom.Testing.fixture(), "during", "during", %{})
             )
  end

  test "a paused definition blocks scheduled occurrences and a pause needs a reason", %{i: i} do
    {:ok, _} = pause(i, "billing", "pause-billing", true)

    command =
      Loom.Schedule.once(
        simple("billing"),
        "nightly",
        "create-nightly",
        %{},
        System.system_time(:millisecond),
        misfire: :coalesce,
        misfire_grace_ms: 0,
        enabled: true,
        reason: "one run"
      )

    {:ok, _} = Loom.create_schedule(i, @context, command)
    assert await_blocked(i, 300) == :definition_paused

    assert {:error, %{reason: :required}} =
             Loom.set_definition_pause(i, @context, %{
               command_id: "blank",
               name: "x",
               expected_revision: 0,
               paused: true,
               reason: "  "
             })
  end

  test "workflow metrics expose scoped run, step and attention gauges", %{i: i} do
    {:ok, %{workflow_id: done}} = submit(i, simple("billing"), "metrics-done")
    {:ok, _} = Loom.Testing.await_status(i, @context, done, :completed)

    {:ok, %{workflow_id: waiting}} =
      Loom.submit(
        i,
        @context,
        Loom.Workflow.submission(Loom.Testing.fixture(), "metrics-gate", "m", %{})
      )

    {:ok, _} = Loom.Testing.await_status(i, @context, waiting, :waiting_for_approval)

    assert {:ok, text} = Loom.Telemetry.workflow_prometheus(i, @context)
    assert text =~ "# TYPE loom_runs gauge\n"
    assert text =~ ~s(loom_runs{status="completed"} 1\n)
    assert text =~ ~s(loom_runs{status="waiting_for_approval"} 1\n)
    assert text =~ ~s(loom_attention_issues{kind="approval_needed"} 1\n)

    assert text =~
             ~s(loom_operation_steps{operation="fixture.draft",operation_version="1",status="completed"} 2\n)

    assert text =~ ~r/loom_run_terminal_duration_seconds\{stat="max"\} \d+\.\d{3}\n/
    refute text =~ "metrics-done"

    other = put_in(@context, [:scope, :resource], "elsewhere")
    assert {:ok, empty} = Loom.Telemetry.workflow_prometheus(i, other)
    assert empty =~ ~s(loom_runs{status="completed"} 0\n)

    assert {:error, %{code: :forbidden}} =
             Loom.Telemetry.workflow_prometheus(
               i,
               put_in(@context, [:actor, :authority_ref], "none")
             )
  end

  defp await_blocked(_, 0), do: flunk("occurrence was not blocked")

  defp await_blocked(i, n) do
    case Loom.schedule_history(i, @context, "nightly") do
      {:ok, %{occurrences: [%{status: :blocked, reason: reason}]}} -> reason
      _ -> Process.sleep(10) && await_blocked(i, n - 1)
    end
  end
end
