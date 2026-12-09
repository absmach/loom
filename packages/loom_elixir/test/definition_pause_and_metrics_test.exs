# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomDefinitionPauseAndMetricsTest do
  use ExUnit.Case, async: false
  require Record

  Record.defrecordp(
    :project,
    Record.extract(:project, from: "../../apps/loom_store/include/loom_store.hrl")
  )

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

  defp pause(i, name, command_id, paused, policy \\ %{}) do
    {:ok, current} = Loom.definition_pause(i, @context, name)

    Loom.set_definition_pause(
      i,
      @context,
      Map.merge(
        %{
          command_id: command_id,
          name: name,
          expected_revision: current.revision,
          paused: paused,
          reason: "maintenance"
        },
        policy
      )
    )
  end

  # The run may still be starting: a cancel made at a revision it has since
  # moved past is refused (stale_revision), so read it again and retry.
  defp cancel_live(i, run, command_id) do
    {:ok, snapshot} = Loom.get(i, @context, run)

    case Loom.cancel(i, @context, Loom.Workflow.cancellation(snapshot, command_id, "done")) do
      {:error, %{code: :stale_revision}} -> cancel_live(i, run, command_id)
      result -> result
    end
  end

  defp gate_run(i, id) do
    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(Loom.Testing.fixture(), id, id, %{}))

    run
  end

  defp await(i, run, status),
    do: Loom.Testing.await_status(i, @context, run, status, timeout: 8_000)

  test "a paused definition holds new runs, keeps others running and releases them on resume",
       %{i: i} do
    assert {:ok, %{paused: false, revision: 0, mode: :hold, held_count: 0}} =
             Loom.definition_pause(i, @context, "draft-review")

    admitted = gate_run(i, "before")
    {:ok, _} = await(i, admitted, :waiting_for_approval)

    assert {:ok, receipt} = pause(i, "draft-review", "pause-1", true)
    assert receipt.paused and receipt.previous_paused == false and receipt.revision == 1

    held = gate_run(i, "during")
    assert {:ok, %{status: :held} = snapshot} = Loom.get(i, @context, held)
    assert Enum.all?(snapshot.steps, &(&1.attempt_count == 0))

    assert {:ok, %{workflow_id: ^held}} =
             Loom.submit(
               i,
               @context,
               Loom.Workflow.submission(Loom.Testing.fixture(), "during", "during", %{})
             )

    assert {:ok, %{held: 1}} =
             Loom.aggregate(i, @context,
               created_from_unix_ms: 0,
               created_before_unix_ms: :os.system_time(:millisecond) + 1
             )
             |> then(fn {:ok, a} -> {:ok, a.by_status} end)

    {:ok, %{workflow_id: other}} = submit(i, simple("billing"), "other")
    {:ok, _} = await(i, other, :completed)
    assert {:ok, %{status: :waiting_for_approval}} = Loom.get(i, @context, admitted)

    assert {:ok, %{held_count: 1, oldest_held_at_unix_ms: at}} =
             Loom.definition_pause(i, @context, "draft-review")

    assert is_integer(at)

    assert {:error, %{code: :stale_revision}} =
             Loom.set_definition_pause(i, @context, %{
               command_id: "late",
               name: "draft-review",
               expected_revision: 0,
               paused: false,
               reason: "resume"
             })

    released_at = :os.system_time(:millisecond)
    assert {:ok, %{paused: false, held_count: 1}} = pause(i, "draft-review", "resume-1", false)
    {:ok, running} = await(i, held, :waiting_for_approval)
    assert running.deadline_unix_ms >= released_at + 60_000
    assert {:ok, %{held_count: 0}} = Loom.definition_pause(i, @context, "draft-review")
    {:ok, events} = Loom.events(i, @context, held)

    assert Enum.map(events.events, & &1.type) |> Enum.take(3) == [
             "workflow_submitted",
             "workflow_released",
             "workflow_started"
           ]
  end

  test "held runs release in arrival order at the configured rate", %{i: i} do
    {:ok, _} = pause(i, "draft-review", "pause-order", true, %{release_per_second: 1})
    runs = for n <- 1..3, do: gate_run(i, "queued-#{n}")
    {:ok, _} = pause(i, "draft-review", "resume-order", false)

    # While the backlog drains, a new submission joins its tail instead of jumping ahead.
    late = gate_run(i, "late")
    assert {:ok, %{status: :held}} = Loom.get(i, @context, late)

    released =
      for run <- runs ++ [late] do
        {:ok, _} = await(i, run, :waiting_for_approval)
        {:ok, events} = Loom.events(i, @context, run)
        Enum.find(events.events, &(&1.type == "workflow_released")).at_unix_ms
      end

    assert released == Enum.sort(released)
    assert List.last(released) - hd(released) >= 2_000
  end

  test "reject mode, a full backlog, cancelling and expiring held runs", %{i: i} do
    # A run accepted before the pause: repeating its submission still returns
    # its receipt (a client retrying a lost reply), while new runs are refused.
    submission = Loom.Workflow.submission(Loom.Testing.fixture(), "early", "early", %{})
    {:ok, receipt} = Loom.submit(i, @context, submission)
    {:ok, _} = pause(i, "draft-review", "reject", true, %{mode: :reject})
    assert {:ok, ^receipt} = Loom.submit(i, @context, submission)

    assert {:error, %{code: :idempotency_conflict}} =
             Loom.submit(i, @context, %{submission | input: %{"changed" => true}})

    {:ok, _} = cancel_live(i, receipt.workflow_id, "cancel-early")

    assert {:error, %{code: :definition_paused}} =
             Loom.submit(
               i,
               @context,
               Loom.Workflow.submission(Loom.Testing.fixture(), "r", "r", %{})
             )

    {:ok, _} =
      pause(i, "draft-review", "hold-one", true, %{mode: :hold, max_held: 1, max_hold_ms: 1_000})

    held = gate_run(i, "only")

    assert {:error, %{code: :definition_hold_full}} =
             Loom.submit(
               i,
               @context,
               Loom.Workflow.submission(Loom.Testing.fixture(), "two", "two", %{})
             )

    {:ok, snapshot} = Loom.get(i, @context, held)

    {:ok, _} =
      Loom.cancel(i, @context, Loom.Workflow.cancellation(snapshot, "cancel-held", "Not needed"))

    assert {:ok, %{status: :cancelled}} = Loom.get(i, @context, held)
    assert {:ok, %{held_count: 0}} = Loom.definition_pause(i, @context, "draft-review")

    stale = gate_run(i, "stale")
    {:ok, expired} = await(i, stale, :cancelled)
    assert Enum.all?(expired.steps, &(&1.attempt_count == 0))
    {:ok, events} = Loom.events(i, @context, stale)
    assert Enum.any?(events.events, &(&1.type == "workflow_hold_expired"))
  end

  # A cancel reads the held run, then commits. If the run changed in between
  # (its hold ended, say), the cancel is refused as stale, not raised.
  test "a cancel of a held run read before it changed is refused as stale", %{i: i} do
    {:ok, _} = pause(i, "draft-review", "hold", true)
    held = gate_run(i, "raced")
    options = :loom_instance.options(i)
    {:ok, p} = :loom_store.get(:loom_services.store(options), :projects, held)
    %{workflow: w} = project(p, :planning_context)
    earlier = project(p, planning_context: %{workflow: %{w | revision: w.revision - 1}})
    audit = %{"actor_id" => "user", "command_id" => "late", "reason" => "late"}

    assert {:error, %{code: :stale_revision}} = :loom_control.cancel_held(earlier, options, audit)
    assert {:ok, %{status: :held}} = Loom.get(i, @context, held)
  end

  test "scheduled occurrences are held, and a pause needs a reason", %{i: i} do
    {:ok, _} = pause(i, "billing", "pause-billing", true)

    command =
      Loom.Schedule.once(
        simple("billing"),
        "nightly",
        "create-nightly",
        %{},
        :os.system_time(:millisecond),
        misfire: :coalesce,
        misfire_grace_ms: 0,
        enabled: true,
        reason: "one run"
      )

    {:ok, _} = Loom.create_schedule(i, @context, command)
    run = await_accepted(i, System.monotonic_time(:millisecond) + 10_000)
    assert {:ok, %{status: :held}} = Loom.get(i, @context, run)
    {:ok, _} = pause(i, "billing", "resume-billing", false)
    {:ok, _} = await(i, run, :completed)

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

  # Until a deadline, not a count of polls: under load a schedule tick may come late.
  defp await_accepted(i, until) do
    case Loom.schedule_history(i, @context, "nightly") do
      {:ok, %{occurrences: [%{status: :accepted, workflow_id: id}]}} ->
        id

      _ ->
        if System.monotonic_time(:millisecond) > until,
          do: flunk("occurrence was not accepted"),
          else: Process.sleep(10) && await_accepted(i, until)
    end
  end
end
