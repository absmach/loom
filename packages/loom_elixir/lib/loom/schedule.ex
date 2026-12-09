# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Schedule do
  @moduledoc """
  Commands for scoped timezone cron expressions, fixed intervals and one-off runs. Definitions and input are immutable.
  Automatic occurrences execute as the creating actor, with fresh host authority.
  Commands keep explicit IDs and reasons; reads and receipt replay do not create
  another workflow. Accepted triggers indicate a durable request, not success.
  """

  @doc """
  Build a paused schedule by default. Explicitly enable it after reviewing its
  start, interval and misfire policy. `:coalesce` submits only the latest due slot;
  `:skip` also skips that slot when it exceeds the configured grace period.
  This interval builder accepts only UTC. Use `cron/6` for numeric five-field calendars with an IANA `:timezone`. Missing local times are skipped; repeated times produce two UTC occurrences.

  `:overlap` decides what happens to an occurrence due while the schedule's
  previous run is unfinished: `:allow` (default) starts it anyway, `:forbid`
  skips it, `:buffer_one` keeps it waiting (one at a time; a newer one replaces
  it) and starts it when the previous run finishes, and `:cancel_other` also
  cancels the previous run so the newest starts soon.
  """
  def create(definition, schedule_id, command_id, input, options) do
    %{
      schema_version: 1,
      command_id: command_id,
      schedule_id: schedule_id,
      definition: definition,
      input: input,
      interval_ms: Keyword.fetch!(options, :interval_ms),
      start_at_unix_ms: Keyword.fetch!(options, :start_at_unix_ms),
      timezone: Keyword.get(options, :timezone, "UTC"),
      misfire: Keyword.fetch!(options, :misfire),
      misfire_grace_ms: Keyword.fetch!(options, :misfire_grace_ms),
      enabled: Keyword.get(options, :enabled, false),
      reason: Keyword.fetch!(options, :reason)
    }
    |> then(fn command ->
      if Keyword.has_key?(options, :overlap),
        do: Map.put(command, :overlap, options[:overlap]),
        else: command
    end)
  end

  @doc "Create a paused numeric five-field timezone cron schedule, using the existing durable occurrence and receipt contracts."
  def cron(definition, schedule_id, command_id, input, expression, options) do
    create(definition, schedule_id, command_id, input, Keyword.put(options, :interval_ms, 60_000))
    |> Map.delete(:interval_ms)
    |> Map.put(:cron, expression)
  end

  @doc """
  Create a paused one-off schedule that submits the workflow once at the absolute
  UTC instant `run_at_unix_ms`. After that occurrence the schedule disables itself;
  enabling it again returns `schedule_exhausted`. A run claimed late follows
  `:misfire`: `:coalesce` still submits it, `:skip` records a skipped occurrence when
  lateness exceeds `:misfire_grace_ms`. Requires `:misfire`, `:misfire_grace_ms` and
  `:reason`; `:enabled` defaults to false. Manual triggers remain available.
  """
  def once(definition, schedule_id, command_id, input, run_at_unix_ms, options) do
    options =
      Keyword.merge(options,
        interval_ms: 60_000,
        start_at_unix_ms: run_at_unix_ms,
        timezone: "UTC"
      )

    create(definition, schedule_id, command_id, input, options)
    |> Map.delete(:interval_ms)
    |> Map.put(:once, true)
  end

  @doc "Validate a cron expression and return its next absolute UTC instant at or after the supplied instant."
  def next_cron(expression, at_unix_ms, timezone \\ "UTC")

  def next_cron(expression, at_unix_ms, timezone)
      when is_integer(at_unix_ms) and at_unix_ms >= 0 do
    with {:ok, parsed} <- :loom_cron.parse(expression),
         {:ok, rules} <- :loom_timezone.rules(timezone) do
      case :loom_timezone.next(parsed, at_unix_ms, rules) do
        :null -> {:error, :exhausted_cron}
        time -> {:ok, time}
      end
    end
  end

  @doc "List the bundled IANA timezone names available for new schedules."
  def timezones, do: :loom_timezone.names()

  @doc "Validate a create command without authorizing it or dispatching work."
  def validate(command), do: :loom_protocol.validate(:create_schedule, command)

  @doc "Change only enabled state; pause does not cancel already claimed occurrences or workflows."
  def change(snapshot, command_id, enabled, reason) do
    %{
      schema_version: 1,
      schedule_id: snapshot.schedule_id,
      command_id: command_id,
      expected_revision: snapshot.revision,
      enabled: enabled,
      reason: reason
    }
  end

  @doc "A backfill of the slots in `[from_unix_ms, until_unix_ms)` (see `Loom.backfill_schedule/3`)."
  def backfill(snapshot, command_id, from_unix_ms, until_unix_ms, reason) do
    %{
      schema_version: 1,
      schedule_id: snapshot.schedule_id,
      command_id: command_id,
      expected_revision: snapshot.revision,
      start_at_unix_ms: from_unix_ms,
      end_before_unix_ms: until_unix_ms,
      reason: reason
    }
  end

  @doc "Trigger one occurrence at the reviewed revision, without changing the automatic cadence."
  def trigger(snapshot, command_id, reason) do
    %{
      schema_version: 1,
      schedule_id: snapshot.schedule_id,
      command_id: command_id,
      expected_revision: snapshot.revision,
      reason: reason
    }
  end
end
