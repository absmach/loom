# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.ScheduleBackfillTest do
  # Backfill runs every past slot of a schedule in a range, paused or not, once
  # each, and every scheduled run knows the slot it serves.
  use ExUnit.Case, async: false

  defmodule Policy do
    def authorize(_, _, _, _), do: :allow
  end

  defmodule Operation do
    def execute(envelope, %{owner: owner}) do
      send(owner, {:slot, envelope.workflow_id, Map.get(envelope, :schedule)})
      Loom.Operation.result(envelope, :completed, %{})
    end
  end

  @hour 3_600_000
  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "tenant", resource: "workspace"},
    actor: %{id: "operator", authority_ref: "grant"}
  }

  setup do
    instance =
      start_supervised!(
        {Loom,
         id: "backfill-#{System.unique_integer([:positive])}",
         storage: :ets,
         authorization: %{module: Policy, options: %{}},
         operations: %{
           {"fixture.draft", "1"} => %{
             module: Operation,
             options: %{owner: self()},
             effect: :read_only
           }
         }}
      )

    definition = %{Loom.Testing.fixture() | steps: [hd(Loom.Testing.fixture().steps)]}
    # Hourly since ten hours ago, paused.
    start = div(System.system_time(:millisecond), @hour) * @hour - 10 * @hour
    %{i: instance, definition: definition, start: start}
  end

  defp create(c, id, options \\ []) do
    command =
      Loom.Schedule.create(
        c.definition,
        id,
        "create-" <> id,
        %{},
        [
          interval_ms: @hour,
          start_at_unix_ms: c.start,
          misfire: :skip,
          misfire_grace_ms: 1000,
          reason: "Hourly report"
        ] ++ options
      )

    {:ok, _} = Loom.create_schedule(c.i, @context, command)
    {:ok, snapshot} = Loom.schedule(c.i, @context, id)
    snapshot
  end

  defp backfill(c, snapshot, id, from, until),
    do:
      Loom.backfill_schedule(
        c.i,
        @context,
        Loom.Schedule.backfill(snapshot, id, from, until, "Rebuild reports")
      )

  defp occurrences(c, id, count) do
    Enum.find_value(1..200, fn _ ->
      {:ok, %{occurrences: o}} = Loom.schedule_history(c.i, @context, id)

      if length(o) == count and Enum.all?(o, &(&1.status == :accepted)),
        do: o,
        else: Process.sleep(50) && nil
    end) || flunk("#{count} accepted occurrences of #{id} never appeared")
  end

  test "a paused schedule backfills each slot of a past range once, oldest first", c do
    snapshot = create(c, "hourly")
    refute snapshot.enabled

    assert {:ok, receipt} = backfill(c, snapshot, "b1", c.start, c.start + 3 * @hour)
    assert %{slots: 3, first_slot_unix_ms: first, last_slot_unix_ms: last} = receipt
    assert {first, last} == {c.start, c.start + 2 * @hour}
    assert {:ok, ^receipt} = backfill(c, snapshot, "b1", c.start, c.start + 3 * @hour)

    runs = occurrences(c, "hourly", 3)
    assert Enum.map(runs, & &1.kind) == [:backfill, :backfill, :backfill]

    assert Enum.map(runs, & &1.scheduled_for_unix_ms) == [
             c.start,
             c.start + @hour,
             c.start + 2 * @hour
           ]

    for %{workflow_id: run, scheduled_for_unix_ms: at, occurrence_id: occurrence} <- runs do
      assert_receive {:slot, ^run,
                      %{kind: :backfill, scheduled_for_unix_ms: ^at, schedule_id: "hourly"}},
                     5_000

      {:ok, done} = Loom.Testing.await_status(c.i, @context, run, :completed)

      assert done.schedule == %{
               schedule_id: "hourly",
               occurrence_id: occurrence,
               kind: :backfill,
               scheduled_for_unix_ms: at
             }
    end

    {:ok, after_run} = Loom.schedule(c.i, @context, "hourly")
    assert after_run.backfill == []
    refute after_run.enabled
  end

  test "a timezone cron schedule backfills its local slots", c do
    command =
      Loom.Schedule.cron(c.definition, "daily-nine", "create-cron", %{}, "0 9 * * *",
        timezone: "Europe/Belgrade",
        start_at_unix_ms: c.start - 72 * @hour,
        misfire: :skip,
        misfire_grace_ms: 1000,
        reason: "Morning digest"
      )

    {:ok, _} = Loom.create_schedule(c.i, @context, command)
    {:ok, snapshot} = Loom.schedule(c.i, @context, "daily-nine")
    from = c.start - 72 * @hour
    {:ok, expected} = Loom.Schedule.next_cron("0 9 * * *", from, "Europe/Belgrade")

    assert {:ok, %{slots: 3, first_slot_unix_ms: ^expected, last_slot_unix_ms: last}} =
             backfill(c, snapshot, "days", from, from + 72 * @hour)

    # Each next local 09:00, so a daylight-saving change in the range is handled.
    {:ok, second} = Loom.Schedule.next_cron("0 9 * * *", expected + 1, "Europe/Belgrade")
    assert {:ok, ^last} = Loom.Schedule.next_cron("0 9 * * *", second + 1, "Europe/Belgrade")
  end

  test "backfill ranges are checked", c do
    snapshot = create(c, "checked")
    now = System.system_time(:millisecond)

    assert {:error, %{code: :backfill_in_future}} =
             backfill(c, snapshot, "f", c.start, now + @hour)

    assert {:error, %{code: :backfill_empty}} =
             backfill(c, snapshot, "e", c.start + 1, c.start + 1000)

    old = create(%{c | start: c.start - 2000 * @hour}, "old")

    assert {:error, %{code: :backfill_too_large}} =
             backfill(c, old, "t", c.start - 2000 * @hour, c.start)

    assert {:error, %{code: :invalid_input}} = backfill(c, snapshot, "r", c.start, c.start)
  end

  test "with overlap forbidden, backfilled slots run one after another", c do
    snapshot = create(c, "serial", overlap: :forbid)
    assert {:ok, %{slots: 2}} = backfill(c, snapshot, "s", c.start, c.start + 2 * @hour)
    [one, two] = occurrences(c, "serial", 2)
    {:ok, first} = Loom.Testing.await_status(c.i, @context, one.workflow_id, :completed)
    {:ok, second} = Loom.get(c.i, @context, two.workflow_id)
    assert second.created_at_unix_ms >= first.finished_at_unix_ms
  end
end
