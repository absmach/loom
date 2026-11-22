defmodule Loom.EventTrigger do
  @moduledoc """
  Builders for event triggers: subscribe a workflow definition to one event type,
  optionally filtered on the event payload. See `Loom.publish_event/3`.
  """

  @doc """
  Build a create command. Options: `:input` (static JSON passed as `params`),
  `:filter` (up to 8 conditions, all of which must match the payload; build them
  with `filter/3`), `:enabled` (default true) and a required `:reason`.
  """
  def create(definition, trigger_id, command_id, event_type, options) do
    %{
      schema_version: 1,
      command_id: command_id,
      trigger_id: trigger_id,
      event_type: event_type,
      definition: definition,
      input: Keyword.get(options, :input, %{}),
      filter: Keyword.get(options, :filter, []),
      enabled: Keyword.get(options, :enabled, true),
      reason: Keyword.fetch!(options, :reason)
    }
  end

  @doc """
  A payload condition: the value at `path` (object keys) equals `value`, or with
  `negate: true` does not. A missing path never equals anything.
  """
  def filter(path, value, options \\ []) do
    key = if Keyword.get(options, :negate, false), do: :not_equals, else: :equals
    Map.put(%{path: path}, key, value)
  end

  @doc "Build a command that enables or disables a trigger at its current revision."
  def change(trigger, command_id, enabled, reason) do
    %{
      command_id: command_id,
      trigger_id: trigger.trigger_id,
      expected_revision: trigger.revision,
      enabled: enabled,
      reason: reason
    }
  end
end
