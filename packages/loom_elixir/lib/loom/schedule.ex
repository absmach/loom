defmodule Loom.Schedule do
  @moduledoc """
  Commands for scoped, fixed UTC intervals. Definitions and input are immutable.
  Automatic occurrences execute as the creating actor, with fresh host authority.
  Commands keep explicit IDs and reasons; reads and receipt replay do not create
  another workflow. Accepted triggers indicate a durable request, not success.
  """

  @doc """
  Build a paused schedule by default. Explicitly enable it after reviewing its
  start, interval and misfire policy. `:coalesce` submits only the latest due slot;
  `:skip` also skips that slot when it exceeds the configured grace period.
  This interval API accepts only UTC; cron and local-calendar/DST rules are separate.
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
  end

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
