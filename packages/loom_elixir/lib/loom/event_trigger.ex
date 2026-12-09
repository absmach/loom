# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.EventTrigger do
  @moduledoc """
  Builders for event triggers: subscribe a workflow definition to one event type,
  optionally filtered on the event payload. See `Loom.publish_event/3`.
  """

  @doc """
  Build a create command. Options: `:input` (static JSON passed as `params`),
  `:filter` (up to 8 conditions, all of which must match the payload; build them
  with `filter/3`), `:enabled` (default true), a required `:reason`, and `:batch`.

  `batch: %{max_size: 1..100, timeout_ms: 1_000..3_600_000, key: path}` collects
  matching events and starts one run per batch, when it holds `max_size` events or
  `timeout_ms` after its first one. With `key` (a payload path), events are batched
  per value at that path. The run input is `%{"events" => [%{"id", "type",
  "payload"}], "trigger_id", "params", "batch" => %{"key", "size"}}`; publishing
  reports `status: :batched` until the event's batch starts a run. A batch holds at
  most 256 KiB of events. The trigger remembers every event it took for at least 7
  days: publishing one again in that time adds nothing and replies with
  `duplicate: true`, `:batched` while its batch is open, then the batch's run (or
  why it was rejected); the same event ID with a different payload is
  `idempotency_conflict`.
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
    |> then(&if(b = Keyword.get(options, :batch), do: Map.put(&1, :batch, b), else: &1))
  end

  @doc """
  A payload condition on the value at `path` (object keys), such as
  `filter(["amount"], 100, op: :gte)` or `filter(["status"], ["paid", "settled"], op: :in)`.

  `op:` picks the operator (default `:equals`):

    * `:equals`, `:not_equals`: exactly the JSON value (or not).
    * `:in`, `:not_in`: one of a list of 1..32 values (or none of them).
    * `:gt`, `:gte`, `:lt`, `:lte`: compares with a number or a string. Strings
      compare in byte order, so ISO 8601 times sort correctly; other types never match.
    * `:exists`: `value` true or false.
    * `:contains`: an array with that element, or a string with that substring.
    * `:starts_with`: a string with that prefix.

  A missing path matches only `:not_equals`, `:not_in` and `exists: false`.
  `negate: true` is the same as `op: :not_equals`.
  """
  def filter(path, value, options \\ []), do: Map.put(%{path: path}, operator(options), value)

  @doc """
  A group that matches when any of 1..8 conditions or groups does, for an "or"
  across different paths: `any_of([filter(["tier"], "gold"), filter(["amount"], 1000, op: :gte)])`.
  Accepted wherever a filter list is (triggers, `cancel_on`, waits for events,
  run search); groups nest up to 4 levels with at most 32 conditions in all.
  """
  def any_of(conditions) when is_list(conditions), do: %{any_of: conditions}

  @doc "A group that matches when all of 1..8 conditions or groups do (inside an `any_of/1`)."
  def all_of(conditions) when is_list(conditions), do: %{all_of: conditions}

  @operators ~w(equals not_equals in not_in gt gte lt lte exists contains starts_with)a

  @doc false
  def operator(options) do
    op =
      if Keyword.get(options, :negate, false),
        do: :not_equals,
        else: Keyword.get(options, :op, :equals)

    true = op in @operators
    op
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
