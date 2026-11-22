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

  test "a one-off schedule submits once, then disables itself and cannot be re-enabled" do
    {instance, context, definition} = fixture()
    at = System.system_time(:millisecond) + 150

    command =
      Loom.Schedule.once(definition, "launch", "create-launch", %{}, at,
        misfire: :coalesce,
        misfire_grace_ms: 0,
        enabled: true,
        reason: "Run the launch workflow once"
      )

    assert command.once == true and command.timezone == "UTC"
    refute Map.has_key?(command, :interval_ms)
    assert {:ok, _} = Loom.create_schedule(instance, context, command)

    assert {:ok, %{once: true, next_due_unix_ms: ^at}} =
             Loom.schedule(instance, context, "launch")

    entry = await_history(instance, context, "launch", 300)

    assert %{status: :accepted, kind: :scheduled, scheduled_for_unix_ms: ^at, missed_count: 0} =
             entry

    assert System.system_time(:millisecond) >= at

    assert {:ok, %{status: :completed}} =
             Loom.Testing.await_status(instance, context, entry.workflow_id, :completed)

    assert {:ok, done} = Loom.schedule(instance, context, "launch")
    assert %{enabled: false, next_due_unix_ms: :null, last_sequence: 1} = done

    assert {:error, %{code: :schedule_exhausted}} =
             Loom.set_schedule(
               instance,
               context,
               Loom.Schedule.change(done, "again", true, "Rerun")
             )
  end

  test "a missed one-off run is skipped beyond its grace and validation rejects mixed cadences" do
    {instance, context, definition} = fixture()

    late =
      Loom.Schedule.once(
        definition,
        "late",
        "create-late",
        %{},
        System.system_time(:millisecond) - 10_000,
        misfire: :skip,
        misfire_grace_ms: 1000,
        enabled: true,
        reason: "Missed while offline"
      )

    assert {:ok, _} = Loom.create_schedule(instance, context, late)
    entry = await_history(instance, context, "late", 300, :skipped)
    assert %{status: :skipped, missed_count: 1, workflow_id: :null} = entry
    assert {:ok, %{enabled: false}} = Loom.schedule(instance, context, "late")

    assert {:error, %{reason: :choose_one_cadence}} =
             Loom.Schedule.validate(Map.put(late, :interval_ms, 60_000))

    assert {:error, %{reason: :once_requires_utc}} =
             Loom.Schedule.validate(%{late | timezone: "Europe/Paris"})
  end

  defp await_history(instance, context, id, remaining, status \\ :accepted)
  defp await_history(_, _, _, 0, _), do: flunk("No one-off occurrence")

  defp await_history(instance, context, id, remaining, status) do
    case Loom.schedule_history(instance, context, id) do
      {:ok, %{occurrences: [%{status: ^status} = entry]}} ->
        entry

      _ ->
        Process.sleep(10)
        await_history(instance, context, id, remaining - 1, status)
    end
  end

  test "timezone cron persists both fold occurrences and applies overlap after recovery" do
    {instance, context, definition} = fixture()
    first = DateTime.to_unix(~U[2099-10-25 00:30:00Z], :millisecond)
    second = first + 3_600_000

    definition = %{
      definition
      | steps: [%{id: "review", kind: :gate, dependencies: [], policy: "review"}]
    }

    for overlap <- [:allow, :forbid] do
      id = Atom.to_string(overlap)

      command =
        Loom.Schedule.cron(definition, id, "create-" <> id, %{}, "30 2 * * *",
          timezone: "Europe/Paris",
          start_at_unix_ms: first,
          misfire: :coalesce,
          misfire_grace_ms: 1000,
          enabled: true,
          overlap: overlap,
          reason: "DST fixture"
        )

      assert {:ok, _} = Loom.create_schedule(instance, context, command)
      assert {:ok, snapshot} = Loom.schedule(instance, context, id)
      assert snapshot.timezone == "Europe/Paris"
      assert snapshot.timezone_database == :loom_timezone.version()
      assert snapshot.next_due_unix_ms == first
    end

    owner = :loom_instance.service(instance, :loom_instance_recovery)
    {registry, options} = :sys.get_state(owner)
    :ok = :sys.suspend(owner)

    try do
      :ok = :loom_schedule.run_due(registry, options, first)
    after
      :sys.resume(owner)
    end

    Process.exit(owner, :kill)
    new_owner = await_new_owner(instance, owner, 100)
    assert :ok = GenServer.call(new_owner, :ready)
    {registry, options} = :sys.get_state(new_owner)
    :ok = :sys.suspend(new_owner)

    try do
      :ok = :loom_schedule.run_due(registry, options, first - 1)
      :ok = :loom_schedule.run_due(registry, options, second)
      :ok = :loom_schedule.run_due(registry, options, second)

      for id <- ["allow", "forbid"] do
        assert {:ok, %{occurrences: [a, b]}} = Loom.schedule_history(instance, context, id)
        assert a.scheduled_for_unix_ms == first
        assert b.scheduled_for_unix_ms == second
        assert a.occurrence_id != b.occurrence_id
        assert a.status == :accepted

        if id == "allow" do
          assert b.status == :accepted
          assert a.workflow_id != b.workflow_id
        else
          assert b.status == :skipped
          assert b.reason == :overlap
        end
      end
    after
      :sys.resume(new_owner)
    end
  end

  test "timezone preview and validation use the same named calendar" do
    {_, _, definition} = fixture()
    first = DateTime.to_unix(~U[2099-10-25 00:30:00Z], :millisecond)
    assert {:ok, next} = Loom.Schedule.next_cron("30 2 * * *", first + 1, "Europe/Paris")
    assert next == first + 3_600_000
    assert "Europe/Paris" in Loom.Schedule.timezones()

    command =
      Loom.Schedule.cron(definition, "zone", "create-zone", %{}, "30 2 * * *",
        timezone: "Europe/Paris",
        start_at_unix_ms: first,
        misfire: :skip,
        misfire_grace_ms: 0,
        reason: "Review calendar"
      )

    assert {:ok, _} = Loom.Schedule.validate(command)
    assert {:error, _} = Loom.Schedule.validate(%{command | timezone: "../UTC"})
    assert {:error, :invalid_timezone} = Loom.Schedule.next_cron("* * * * *", first, "Made/Up")
  end

  defp await_new_owner(_, _, 0), do: flunk("recovery owner did not restart")

  defp await_new_owner(instance, old, tries) do
    case :loom_instance.service(instance, :loom_instance_recovery) do
      pid when is_pid(pid) and pid != old ->
        pid

      _ ->
        Process.sleep(10)
        await_new_owner(instance, old, tries - 1)
    end
  end
end
