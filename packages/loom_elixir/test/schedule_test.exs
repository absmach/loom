# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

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

  # The shared test storage (PostgreSQL in the PostgreSQL run), its own instance
  # ID and scope; the spec restarts the same instance.
  defp durable_fixture do
    operation = %{module: Operation, options: %{}, effect: :read_only}

    spec = [
      id: Loom.PostgresTestStorage.id(),
      storage: Loom.PostgresTestStorage.storage(),
      authorization: %{module: Policy, options: %{}},
      operations: %{{"fixture.draft", "1"} => operation}
    ]

    context = %{
      schema_version: 1,
      scope: %{application: "sdk", tenant: "tenant", resource: Loom.PostgresTestStorage.id()},
      actor: %{id: "operator", authority_ref: "grant"}
    }

    definition = %{Loom.Testing.fixture() | steps: [hd(Loom.Testing.fixture().steps)]}
    {start_durable(spec), context, definition, spec}
  end

  defp start_durable(spec),
    do: start_supervised!(Supervisor.child_spec({Loom, spec}, id: :durable))

  # One scheduler pass at an explicit instant, with the owner's own passes held.
  defp pass(instance, now) do
    owner = :loom_instance.service(instance, :loom_instance_recovery)
    {registry, options} = :sys.get_state(owner)
    :ok = :sys.suspend(owner)

    try do
      :ok = :loom_schedule.run_due(registry, options, now)
    after
      :sys.resume(owner)
    end
  end

  defp gated(definition),
    do: %{
      definition
      | steps: [%{id: "review", kind: :gate, dependencies: [], policy: "review"}]
    }

  defp overlapping(definition, id, overlap, start),
    do:
      Loom.Schedule.create(definition, id, "create-" <> id, %{},
        interval_ms: 60_000,
        start_at_unix_ms: start,
        misfire: :coalesce,
        misfire_grace_ms: 1000,
        enabled: true,
        overlap: overlap,
        reason: "Overlap fixture"
      )

  @tag :postgres
  test "a waiting occurrence survives a restart and starts when the previous run finishes" do
    {instance, context, definition, spec} = durable_fixture()
    start = DateTime.to_unix(~U[2099-01-01 00:00:00Z], :millisecond)

    {:ok, _} =
      Loom.create_schedule(
        instance,
        context,
        overlapping(gated(definition), "kept", :buffer_one, start)
      )

    pass(instance, start)
    pass(instance, start + 60_000)

    {:ok, %{occurrences: [%{workflow_id: first}, %{status: :buffered}]}} =
      Loom.schedule_history(instance, context, "kept")

    :ok = stop_supervised(:durable)
    instance = start_durable(spec)

    {:ok, %{buffered_sequence: 2, overlap: :buffer_one}} =
      Loom.schedule(instance, context, "kept")

    {:ok, %{occurrences: [_, %{status: :buffered}]}} =
      Loom.schedule_history(instance, context, "kept")

    # Restart recovery may still move the run's revision on: read it again until
    # the cancel names the current one.
    Enum.find_value(1..200, fn _ ->
      with {:ok, %{status: :waiting_for_approval} = s} <- Loom.get(instance, context, first),
           {:ok, _} <- Loom.cancel(instance, context, Loom.Workflow.cancellation(s, "end", "end")) do
        true
      else
        _ -> Process.sleep(25) && nil
      end
    end) || flunk("the previous run could not be cancelled")

    {:ok, _} = Loom.Testing.await_status(instance, context, first, :cancelled, timeout: 10_000)
    pass(instance, start + 60_000)

    assert {:ok, %{occurrences: [_, %{status: :accepted, workflow_id: second}]}} =
             Loom.schedule_history(instance, context, "kept")

    assert {:ok, %{status: :waiting_for_approval}} =
             Loom.Testing.await_status(instance, context, second, :waiting_for_approval)
  end

  test "buffer_one keeps the newest waiting occurrence; cancel_other cancels the previous run" do
    {instance, context, definition, _} = durable_fixture()
    start = DateTime.to_unix(~U[2099-01-01 00:00:00Z], :millisecond)
    minute = 60_000
    definition = gated(definition)

    for overlap <- [:buffer_one, :cancel_other] do
      id = Atom.to_string(overlap)

      {:ok, _} =
        Loom.create_schedule(instance, context, overlapping(definition, id, overlap, start))

      assert {:ok, %{overlap: ^overlap}} = Loom.schedule(instance, context, id)
    end

    pass = &pass(instance, &1)

    history = fn id ->
      {:ok, %{occurrences: o}} = Loom.schedule_history(instance, context, id)
      o
    end

    cancel = fn run, command_id ->
      {:ok, s} = Loom.get(instance, context, run)
      {:ok, _} = Loom.cancel(instance, context, Loom.Workflow.cancellation(s, command_id, "end"))
      {:ok, _} = Loom.Testing.await_status(instance, context, run, :cancelled, timeout: 10_000)
    end

    pass.(start)
    [%{status: :accepted, workflow_id: first}] = history.("buffer_one")
    [%{status: :accepted, workflow_id: other}] = history.("cancel_other")

    # Due while the previous run waits: kept, not skipped.
    pass.(start + minute)
    assert [_, %{status: :buffered, workflow_id: :null}] = history.("buffer_one")
    assert {:ok, %{buffered_sequence: 2}} = Loom.schedule(instance, context, "buffer_one")

    # A manual run is refused while one is unfinished.
    {:ok, snapshot} = Loom.schedule(instance, context, "buffer_one")

    assert {:error, %{code: :schedule_overlap}} =
             Loom.trigger_schedule(
               instance,
               context,
               Loom.Schedule.trigger(snapshot, "now", "manual")
             )

    # cancel_other stopped the previous run; the next pass starts the waiting one.
    {:ok, _} = Loom.Testing.await_status(instance, context, other, :cancelled, timeout: 10_000)
    pass.(start + minute)

    assert [
             %{status: :accepted},
             %{status: :accepted, workflow_id: second, cancelled_workflow_id: ^other}
           ] =
             history.("cancel_other")

    assert second != other

    # A newer occurrence replaces the waiting one, which is recorded skipped.
    pass.(start + 2 * minute)

    assert [_, %{status: :skipped, reason: :superseded, superseded_by: 3}, %{status: :buffered}] =
             history.("buffer_one")

    {:ok, still} = Loom.get(instance, context, first)
    assert still.status == :waiting_for_approval

    # When the previous run finishes, the waiting one starts.
    cancel.(first, "end-first")
    pass.(start + 2 * minute)
    assert [_, _, %{status: :accepted, workflow_id: third}] = history.("buffer_one")
    assert {:ok, %{buffered_sequence: :null}} = Loom.schedule(instance, context, "buffer_one")

    # Pausing the schedule drops a waiting occurrence instead of starting it later.
    pass.(start + 3 * minute)
    assert %{status: :buffered} = List.last(history.("buffer_one"))
    {:ok, current} = Loom.schedule(instance, context, "buffer_one")

    {:ok, _} =
      Loom.set_schedule(instance, context, Loom.Schedule.change(current, "pause", false, "stop"))

    assert %{status: :skipped, reason: :paused} = List.last(history.("buffer_one"))
    cancel.(third, "end-third")
    pass.(start + 3 * minute)
    assert %{status: :skipped} = List.last(history.("buffer_one"))
    assert length(history.("buffer_one")) == 4
  end

  # A suspended run ends only when someone ends it: without this the schedule would
  # start nothing more.
  test "cancel_other cancels a previous run a limit suspended" do
    {instance, context, definition, _} = durable_fixture()
    start = DateTime.to_unix(~U[2099-01-01 00:00:00Z], :millisecond)
    definition = Map.put(definition, :admission_policy, :suspend)

    limit = fn max ->
      {:ok, current} = Loom.outstanding_capacity(instance, context)

      {:ok, _} =
        Loom.set_outstanding_capacity(instance, context, %{
          schema_version: 1,
          command_id: "limit-#{max}",
          expected_revision: current.revision,
          max_outstanding: max,
          reason: "hold"
        })
    end

    limit.(0)

    {:ok, _} =
      Loom.create_schedule(
        instance,
        context,
        overlapping(definition, "held", :cancel_other, start)
      )

    pass(instance, start)

    {:ok, %{occurrences: [%{workflow_id: first}]}} =
      Loom.schedule_history(instance, context, "held")

    {:ok, _} = Loom.Testing.await_status(instance, context, first, :suspended)
    limit.(10)
    pass(instance, start + 60_000)
    {:ok, _} = Loom.Testing.await_status(instance, context, first, :cancelled)
    pass(instance, start + 60_000)

    assert {:ok,
            %{
              occurrences: [
                _,
                %{status: :accepted, workflow_id: second, cancelled_workflow_id: ^first}
              ]
            }} = Loom.schedule_history(instance, context, "held")

    {:ok, _} = Loom.Testing.await_status(instance, context, second, :completed)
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
