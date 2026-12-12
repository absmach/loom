# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.Command do
  @moduledoc false

  @revision [:command_id, :expected_revision]
  @attempt @revision ++ [:step_id, :attempt_id]
  @measurements [
    {:status, {:enum, [:reported, :not_applicable, :unknown]}},
    {:counters, {:objects, [:name, :unit, :value], 0, 16}}
  ]
  @bulk_operations [:cancel, :pause, :unpause, :resume, :retry, :rewind, :message]
  # A bulk selection: the run list filters; the engine checks bounds and requires one.
  @selection [
    {:status,
     {:optional,
      {:enum,
       ~w(running waiting_for_approval paused cancelling completed failed rejected cancelled suspended held)a}}},
    {:name, :optional},
    {:tag, :optional},
    {:search, :optional},
    {:where, {:optional, {:conditions, 1, 8}}},
    {:worker_build, :optional},
    {:created_from_unix_ms, :optional},
    {:created_before_unix_ms, :optional},
    {:scan_limit, :optional}
  ]
  @schemas %{
    bulk_select: [
      :command_id,
      :reason,
      {:operation, {:enum, @bulk_operations}},
      {:selection, {:object, @selection}},
      {:limit, :optional},
      {:step_id, :optional},
      {:journal, {:optional, {:enum, [:reuse, :fresh]}}},
      {:value, {:optional, :json}}
    ],
    bulk_preview: [
      {:operation, {:enum, @bulk_operations}},
      {:selection, {:object, @selection}},
      {:limit, :optional}
    ],
    lease_get: [:resource_id],
    lease_prepare: [:resource_id, :command_id, :expected_fence, :holder_id, :ttl_ms],
    lease_activate: [:resource_id, :command_id, :expected_fence, :receipt_ref],
    lease_release: [:resource_id, :command_id, :expected_fence, :receipt_ref],
    signal:
      @revision ++
        [:step_id, :signal_name, {:value, :json}, {:wait_ms, :optional}, {:wait_key, :optional}],
    message: [:message_id, {:value, :json}],
    run_query: [:name, {:args, {:optional, :json}}, {:timeout_ms, :optional}],
    set_capacity: @revision ++ [:max_workers, :reason],
    set_outstanding_capacity: @revision ++ [{:max_outstanding, :json}, :reason],
    set_budget: @revision ++ [{:budget_microunits, :json}, :reason],
    correct_usage:
      @revision ++ [:expected_usage_microunits, :usage_microunits, :receipt_ref, :reason],
    report_attempt:
      @revision ++
        [
          :reason,
          {:measurements, {:optional, {:versioned, @measurements}}},
          {:attribution,
           {:optional,
            {:object,
             [
               {:status, {:enum, [:reported, :unknown, :not_applicable]}},
               {:identities, {:objects, [:kind, :name, {:source, :optional}], 0, 8}}
             ]}}}
        ],
    retry: @attempt,
    reconcile: @attempt,
    cancel_effect: @attempt,
    resume: @revision,
    pause: [:command_id, {:expected_revision, :optional}, :reason],
    unpause: [:command_id, {:expected_revision, :optional}, :reason],
    answer: [
      :command_id,
      {:expected_revision, :optional},
      :step_id,
      {:key, :optional},
      {:answer, :json}
    ],
    resolve_step: [
      :command_id,
      {:expected_revision, :optional},
      :step_id,
      {:outcome, {:enum, [:completed, :skipped, :failed]}},
      {:output, {:optional, :json}},
      :reason
    ],
    score_run: [:score_id, :name, :value, {:comment, :optional}],
    set_breakpoints: [
      :command_id,
      {:expected_revision, :optional},
      {:breakpoints, {:objects, [:step_id, {:key_prefix, :optional}], 0, 16}}
    ],
    reschedule_timer: [
      :command_id,
      {:expected_revision, :optional},
      :step_id,
      {:wake_at_unix_ms, :optional},
      {:delay_ms, :optional},
      :reason
    ],
    schedule_retry: @attempt ++ [:not_before_unix_ms],
    cancel_retry: @revision ++ [:schedule_command_id],
    bulk_cancel: [
      :command_id,
      :reason,
      {:targets, {:objects, [:workflow_id, :expected_revision], 20}}
    ],
    bulk_retry: [
      :command_id,
      :reason,
      {:targets, {:objects, [:workflow_id, :expected_revision, :step_id, :attempt_id], 20}}
    ],
    create_schedule: [
      :command_id,
      :schedule_id,
      :workflow,
      :version,
      {:input, :json},
      :reason,
      :start_at_unix_ms,
      :timezone,
      :misfire_grace_ms,
      :enabled,
      {:misfire, {:enum, [:skip, :coalesce]}},
      {:overlap, {:optional, {:enum, [:allow, :forbid, :buffer_one, :cancel_other]}}},
      {:interval_ms, :optional},
      {:cron, :optional},
      {:once, :optional}
    ],
    set_schedule: @revision ++ [:enabled, :reason],
    create_event_trigger: [
      :command_id,
      :trigger_id,
      :event_type,
      :workflow,
      :version,
      {:input, :json},
      :enabled,
      :reason,
      {:filter, {:optional, {:conditions, 0, 8}}},
      {:batch, {:optional, {:object, [:max_size, :timeout_ms, {:key, {:optional, :json}}]}}}
    ],
    set_event_trigger: @revision ++ [:enabled, :reason],
    publish_event: [:event_id, :type, {:payload, :json}],
    workflow_request: [:request_id, :step_id, :name, {:value, :json}, :timeout_ms],
    set_definition_pause:
      @revision ++
        [
          :paused,
          :reason,
          {:mode, {:optional, {:enum, [:hold, :reject]}}},
          {:max_held, :optional},
          {:max_hold_ms, :optional},
          {:release_per_second, :optional}
        ],
    set_worker_build:
      @revision ++
        [
          {:current, :json},
          :reason,
          {:ramp,
           {:optional,
            {:nullable,
             {:object,
              [
                :build,
                :percent,
                {:rollback,
                 {:optional,
                  {:object,
                   [
                     {:min_runs, :optional},
                     {:max_failure_percent, :optional},
                     {:score, {:optional, {:object, [:name, :min_scores, :below]}}}
                   ]}}}
              ]}}}}
        ],
    clear_step_cache: [:namespace],
    put_memory: [{:value, :json}, {:expected_revision, :optional}, {:ttl_ms, :optional}],
    delete_memory: [{:expected_revision, :optional}],
    set_rate_limit:
      @revision ++
        [
          :limiter,
          :reason,
          {:limit, :optional},
          {:period_ms, :optional},
          {:partition, {:optional, {:enum, [:instance, :tenant]}}},
          {:max_keys, :optional},
          {:remove, :optional}
        ],
    set_circuit_breaker: [
      :command_id,
      :circuit_breaker,
      {:state, {:enum, [:open, :closed, :auto]}},
      :reason
    ],
    recover_build: [
      :command_id,
      :bad_build,
      :reason,
      {:statuses, {:optional, {:enums, [:failed, :completed, :cancelled, :rejected], 4}}},
      {:workflow_ids, {:optional, {:strings, 100}}},
      {:journal, {:optional, {:enum, [:reuse, :fresh]}}},
      {:limit, {:optional, :scalar}}
    ],
    trigger_schedule: @revision ++ [:reason],
    backfill_schedule: @revision ++ [:start_at_unix_ms, :end_before_unix_ms, :reason]
  }

  # Field names come solely from these schemas. Never atomize incoming objects.
  # Exact numeric/text bounds and cross-field invariants remain native validators.
  def decode(body, schema) do
    with {:ok, command} <- object(body, Map.fetch!(@schemas, schema)) do
      {:ok, Map.put(command, :schema_version, 1)}
    end
  end

  def definition(config, principal, workflow, version) do
    case Loom.Server.Catalogue.fetch(config, principal, {workflow, version}) do
      {:ok, definition} -> {:ok, definition}
      {:error, code} -> error(code)
    end
  end

  def object(value, fields) when is_map(value) do
    spec =
      Map.new(fields, fn
        {key, type} -> {Atom.to_string(key), {key, type}}
        key -> {Atom.to_string(key), {key, :scalar}}
      end)

    required = for {name, {_, type}} <- spec, not optional?(type), do: name

    if Map.keys(value) -- Map.keys(spec) == [] and required -- Map.keys(value) == [] do
      Enum.reduce_while(value, {:ok, %{}}, fn {name, raw}, {:ok, result} ->
        {key, type} = Map.fetch!(spec, name)

        case field(raw, type) do
          {:ok, converted} -> {:cont, {:ok, Map.put(result, key, converted)}}
          error -> {:halt, error}
        end
      end)
    else
      error(:invalid_request)
    end
  end

  def object(_, _), do: error(:invalid_request)

  # A condition is a path and one operator, or an `any_of` / `all_of` group of
  # conditions; the engine checks operands, nesting depth and the total count.
  @condition_fields [
    {:path, :json}
    | Enum.map(
        ~w(equals not_equals in not_in gt gte lt lte exists contains starts_with)a,
        &{&1, {:optional, :json}}
      )
  ]
  @group_fields [
    any_of: {:optional, {:conditions, 1, 8}},
    all_of: {:optional, {:conditions, 1, 8}}
  ]

  def conditions(values, min, max), do: field(values, {:conditions, min, max})

  defp condition(%{"any_of" => _} = value), do: object(value, @group_fields)
  defp condition(%{"all_of" => _} = value), do: object(value, @group_fields)
  defp condition(value), do: object(value, @condition_fields)

  def input(value) do
    {:ok, json(value, 0)}
  catch
    :input_too_deep -> error(:invalid_request)
  end

  defp field(value, :json), do: input(value)
  defp field(value, {:optional, type}), do: field(value, type)
  defp field(value, {:object, fields}), do: object(value, fields)
  defp field(nil, {:nullable, _}), do: {:ok, :null}
  defp field(value, {:nullable, type}), do: field(value, type)

  defp field(value, {:versioned, fields}) do
    with {:ok, result} <- object(value, fields), do: {:ok, Map.put(result, :schema_version, 1)}
  end

  defp field(value, {:enum, choices}) do
    case Enum.find(choices, &(Atom.to_string(&1) == value)) do
      nil -> error(:invalid_request)
      choice -> {:ok, choice}
    end
  end

  defp field(values, {:objects, fields, max}), do: field(values, {:objects, fields, 1, max})

  defp field(values, {:enums, choices, max})
       when is_list(values) and values != [] and length(values) <= max do
    Enum.reduce_while(values, {:ok, []}, fn value, {:ok, results} ->
      case field(value, {:enum, choices}) do
        {:ok, choice} -> {:cont, {:ok, [choice | results]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, results} -> {:ok, Enum.reverse(results)}
      error -> error
    end
  end

  defp field(values, {:strings, max})
       when is_list(values) and values != [] and length(values) <= max do
    if Enum.all?(values, &is_binary/1), do: {:ok, values}, else: error(:invalid_request)
  end

  defp field(_, {:enums, _, _}), do: error(:invalid_request)
  defp field(_, {:strings, _}), do: error(:invalid_request)

  defp field(values, {:objects, fields, min, max})
       when is_list(values) and length(values) >= min and length(values) <= max do
    Enum.reduce_while(values, {:ok, []}, fn value, {:ok, results} ->
      case object(value, fields) do
        {:ok, result} -> {:cont, {:ok, [result | results]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, results} -> {:ok, Enum.reverse(results)}
      error -> error
    end
  end

  defp field(_, {:objects, _, _, _}), do: error(:invalid_request)

  defp field(values, {:conditions, min, max})
       when is_list(values) and length(values) >= min and length(values) <= max do
    Enum.reduce_while(values, {:ok, []}, fn value, {:ok, results} ->
      case condition(value) do
        {:ok, result} -> {:cont, {:ok, [result | results]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, results} -> {:ok, Enum.reverse(results)}
      error -> error
    end
  end

  defp field(_, {:conditions, _, _}), do: error(:invalid_request)
  defp field(value, _) when is_map(value) or is_list(value), do: error(:invalid_request)
  defp field(value, _), do: {:ok, value}

  defp optional?(:optional), do: true
  defp optional?({:optional, _}), do: true
  defp optional?(_), do: false

  defp json(_, depth) when depth > 24, do: throw(:input_too_deep)
  defp json(nil, _), do: :null

  defp json(value, depth) when is_map(value),
    do: Map.new(value, fn {k, v} -> {k, json(v, depth + 1)} end)

  defp json(value, depth) when is_list(value), do: Enum.map(value, &json(&1, depth + 1))
  defp json(value, _), do: value
  defp error(code), do: {:error, %{code: code}}
end
