defmodule Loom.ScheduleTest do
  use ExUnit.Case, async: true

  defmodule Policy do
    def authorize(_, _, _, _), do: :allow
  end

  defmodule Operation do
    def execute(envelope, _),
      do: Loom.Operation.result(envelope, :completed, %{"scheduled" => true})
  end

  defp fixture do
    operation = %{module: Operation, options: %{}, effect: :read_only}

    instance =
      start_supervised!(
        {Loom,
         id: "schedule-sdk-#{System.unique_integer([:positive])}",
         storage: :ets,
         authorization: %{module: Policy, options: %{}},
         operations: %{{"fixture.draft", "1"} => operation}}
      )

    context = %{
      schema_version: 1,
      scope: %{application: "sdk", tenant: "tenant", resource: "workspace"},
      actor: %{id: "operator", authority_ref: "grant"}
    }

    definition = %{Loom.Testing.fixture() | steps: [hd(Loom.Testing.fixture().steps)]}
    {instance, context, definition}
  end

  test "paused templates, exact manual triggers, history pagination and passive receipts" do
    {instance, context, definition} = fixture()

    assert {:ok, %{schedules: [], instance_id: instance_id, scope: scope}} =
             Loom.schedules(instance, context)

    assert scope == context.scope
    assert is_binary(instance_id)

    command =
      Loom.Schedule.create(definition, "daily", "create-daily", %{"fixture" => true},
        interval_ms: 86_400_000,
        start_at_unix_ms: System.system_time(:millisecond) + 60_000,
        misfire: :coalesce,
        misfire_grace_ms: 1000,
        reason: "Review daily fixture"
      )

    assert {:ok, _} = Loom.Schedule.validate(command)
    assert {:ok, receipt} = Loom.create_schedule(instance, context, command)
    assert {:ok, ^receipt} = Loom.create_schedule(instance, context, command)
    assert {:ok, current} = Loom.schedule(instance, context, "daily")
    refute current.enabled
    assert {:ok, %{schedules: [^current]}} = Loom.schedules(instance, context)
    first = Loom.Schedule.trigger(current, "first", "Reviewed manual trigger")
    assert {:ok, fired} = Loom.trigger_schedule(instance, context, first)
    assert {:ok, ^fired} = Loom.trigger_schedule(instance, context, first)

    assert {:ok, %{occurrences: [%{workflow_id: id, status: :accepted}]}} =
             Loom.schedule_history(instance, context, "daily")

    assert {:ok, %{status: :completed}} =
             Loom.Testing.await_status(instance, context, id, :completed)

    assert {:ok, _} =
             Loom.trigger_schedule(
               instance,
               context,
               Loom.Schedule.trigger(current, "second", "Second explicit trigger")
             )

    assert {:ok, %{occurrences: [%{sequence: 1}], next_cursor: 1, has_more: true}} =
             Loom.schedule_history(instance, context, "daily", limit: 1)

    assert {:ok, %{occurrences: [%{sequence: 2}], has_more: false}} =
             Loom.schedule_history(instance, context, "daily", after_sequence: 1)

    assert {:ok, ^fired} = Loom.schedule_result(instance, context, "first")
    assert {:ok, %{last_sequence: 2, revision: 1}} = Loom.schedule(instance, context, "daily")

    assert {:ok, _} =
             Loom.set_schedule(
               instance,
               context,
               Loom.Schedule.change(current, "enable", true, "Enable future runs")
             )

    assert {:error, %{code: :stale_revision}} =
             Loom.set_schedule(
               instance,
               context,
               Loom.Schedule.change(current, "stale-pause", false, "Stale preview")
             )
  end

  test "automatic UTC occurrences coalesce missed slots and pause without cancelling their workflow" do
    {instance, context, definition} = fixture()

    command =
      Loom.Schedule.create(definition, "periodic", "create", %{},
        interval_ms: 60_000,
        start_at_unix_ms: System.system_time(:millisecond) - 180_000,
        misfire: :coalesce,
        misfire_grace_ms: 1000,
        enabled: true,
        reason: "Start recurring fixture"
      )

    assert {:ok, _} = Loom.create_schedule(instance, context, command)
    entry = await_occurrence(instance, context, 300)
    assert %{status: :accepted, missed_count: 3, kind: :scheduled} = entry
    assert {:ok, current} = Loom.schedule(instance, context, "periodic")

    assert {:ok, _} =
             Loom.set_schedule(
               instance,
               context,
               Loom.Schedule.change(current, "pause", false, "Finished testing")
             )

    assert {:ok, %{status: :completed}} =
             Loom.Testing.await_status(instance, context, entry.workflow_id, :completed)

    assert {:ok, %{enabled: false, last_sequence: 1}} =
             Loom.schedule(instance, context, "periodic")

    assert {:error, _} =
             Loom.create_schedule(instance, context, %{command | timezone: "Europe/Paris"})
  end

  defp await_occurrence(_, _, 0), do: flunk("No recurring occurrence")

  defp await_occurrence(instance, context, remaining) do
    case Loom.schedule_history(instance, context, "periodic") do
      {:ok, %{occurrences: [%{status: :accepted} = entry]}} ->
        entry

      _ ->
        Process.sleep(10)
        await_occurrence(instance, context, remaining - 1)
    end
  end
end
