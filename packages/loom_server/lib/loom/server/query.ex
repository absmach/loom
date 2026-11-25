defmodule Loom.Server.Query do
  @moduledoc false

  @max_integer 9_007_199_254_740_991
  @statuses ~w(running waiting_for_approval cancelling completed failed rejected cancelled suspended held)a
  @schemas %{
    authoring: [limit: {:integer, 1, 20}, cursor: {:text, 128}],
    none: [],
    measurements: [
      metrics: :metrics,
      attempt_scan_limit: {:integer, 1, 10_000},
      include_contributors: :boolean,
      contributor_cursor: {:text, 1024},
      contributor_limit: {:integer, 1, 100}
    ],
    list: [
      where: :conditions,
      tag: {:text, 64},
      worker_build: {:text, 256},
      after_id: {:text, 256},
      limit: {:integer, 1, 100},
      order: {:enum, [:workflow_id, :created_desc]},
      cursor: {:text, 1024},
      search: {:text, 256},
      status: {:enum, @statuses},
      created_from_unix_ms: {:integer, 0, @max_integer},
      created_before_unix_ms: {:integer, 0, @max_integer},
      scan_limit: {:integer, 1, 200_000},
      include_execution: :boolean,
      execution_scan_limit: {:integer, 1, 200_000},
      include_usage: :boolean,
      include_contributors: :boolean,
      contributor_cursor: {:text, 1024},
      contributor_limit: {:integer, 1, 100},
      attempt_scan_limit: {:integer, 1, 200_000}
    ],
    attempts: [
      include_waits: :boolean,
      limit: {:integer, 1, 100},
      cursor: {:text, 1024},
      attempt_scan_limit: {:integer, 1, 10_000}
    ],
    evidence: [after_sequence: {:integer, 0, @max_integer}, limit: {:integer, 1, 64}],
    stream: [
      after: {:integer, 0, @max_integer},
      limit: {:integer, 1, 500},
      wait_ms: {:integer, 0, 25_000}
    ],
    events: [
      after_sequence: {:integer, 0, @max_integer},
      limit: {:integer, 1, 100},
      types: :event_types
    ],
    discovery: [
      cursor: {:text, 1024},
      limit: {:integer, 1, 100},
      search: {:text, 256},
      type: {:text, 256},
      scan_limit: {:integer, 1, 10_000},
      event_scan_limit: {:integer, 1, 10_000}
    ],
    attention: [
      cursor: {:text, 1024},
      limit: {:integer, 1, 100},
      scan_limit: {:integer, 1, 10_000},
      attempt_scan_limit: {:integer, 1, 10_000},
      kind:
        {:enum,
         [
           :all,
           :approval_needed,
           :outcome_unknown,
           :recovery_required,
           :cleanup_unconfirmed,
           :capacity_blocked,
           :budget_blocked
         ]}
    ],
    sessions: [
      cursor: {:text, 1024},
      limit: {:integer, 1, 100},
      scan_limit: {:integer, 1, 10_000},
      session: :session
    ],
    history: [
      from_unix_ms: {:integer, 0, @max_integer},
      before_unix_ms: {:integer, 0, @max_integer},
      bucket_ms: {:integer, 1, @max_integer},
      search: {:text, 256},
      status: {:enum, @statuses},
      scan_limit: {:integer, 1, 200_000}
    ],
    schedules: [after_id: {:text, 256}, limit: {:integer, 1, 100}],
    schedule_history: [after_sequence: {:integer, 0, @max_integer}, limit: {:integer, 1, 100}]
  }

  # Fixed schemas supply all atoms. URI.query_decoder preserves duplicates rather
  # than allowing a map decoder to silently select one interpretation.
  def decode(query, schema) when byte_size(query) <= 8192 do
    if Regex.match?(~r/%(?![0-9A-Fa-f]{2})/, query),
      do: raise(ArgumentError, "malformed percent encoding")

    fields =
      Map.new(schema(schema), fn {key, type} ->
        {Atom.to_string(key), {key, type}}
      end)

    query
    |> URI.query_decoder()
    |> Enum.reduce_while({:ok, %{}}, fn {name, raw}, {:ok, values} ->
      case Map.fetch(fields, name) do
        {:ok, {key, type}} ->
          cond do
            Map.has_key?(values, key) ->
              {:halt, invalid(name, :duplicate_parameter)}

            true ->
              case parse(raw, type) do
                {:ok, value} -> {:cont, {:ok, Map.put(values, key, value)}}
                :error -> {:halt, invalid(name, :invalid_parameter)}
              end
          end

        :error ->
          {:halt, invalid(nil, :unknown_parameter)}
      end
    end)
    |> case do
      {:ok, values} -> {:ok, Map.to_list(values)}
      error -> error
    end
  rescue
    ArgumentError -> invalid(nil, :malformed_query)
  end

  def decode(_, _), do: invalid(nil, :query_too_large)

  defp schema(:aggregate), do: Keyword.drop(@schemas.list, [:after_id, :limit, :order, :cursor])
  defp schema(name), do: Map.fetch!(@schemas, name)

  def sequence(raw), do: parse(raw, {:integer, 0, @max_integer})

  # Structured options are JSON in a single query field, so duplicate query
  # parameters remain errors and opaque user strings cannot become schema atoms.
  defp parse(raw, :session) do
    with {:ok, value} <- Jason.decode(raw),
         {:ok, session} <- Loom.Server.Command.object(value, [:namespace, :id]),
         true <- Enum.all?(Map.values(session), &(is_binary(&1) and byte_size(&1) in 1..256)) do
      {:ok, session}
    else
      _ -> :error
    end
  end

  defp parse(raw, :event_types) do
    case Jason.decode(raw) do
      {:ok, values} when is_list(values) and length(values) in 1..16 ->
        if Enum.all?(values, &(is_binary(&1) and byte_size(&1) in 1..256)),
          do: {:ok, values},
          else: :error

      _ ->
        :error
    end
  end

  # Search conditions: a JSON array of up to 8 `{"path": [...], "<operator>": value}`.
  # Field names come from the fixed list; the engine validates paths and operands.
  @condition_fields [
    {:path, :json}
    | Enum.map(
        ~w(equals not_equals in not_in gt gte lt lte exists contains starts_with)a,
        &{&1, {:optional, :json}}
      )
  ]
  defp parse(raw, :conditions) do
    with {:ok, values} when is_list(values) and length(values) in 1..8 <- Jason.decode(raw) do
      Enum.reduce_while(values, {:ok, []}, fn value, {:ok, result} ->
        case Loom.Server.Command.object(value, @condition_fields) do
          {:ok, condition} -> {:cont, {:ok, [condition | result]}}
          _ -> {:halt, :error}
        end
      end)
      |> case do
        {:ok, conditions} -> {:ok, Enum.reverse(conditions)}
        _ -> :error
      end
    else
      _ -> :error
    end
  end

  defp parse(raw, :metrics) do
    with {:ok, values} when is_list(values) and length(values) in 1..16 <- Jason.decode(raw) do
      Enum.reduce_while(values, {:ok, []}, fn value, {:ok, result} ->
        case Loom.Server.Command.object(value, [:name, :unit]) do
          {:ok, metric} -> {:cont, {:ok, [metric | result]}}
          _ -> {:halt, :error}
        end
      end)
      |> case do
        {:ok, result} -> {:ok, Enum.reverse(result)}
        _ -> :error
      end
    else
      _ -> :error
    end
  end

  defp parse(raw, {:integer, low, high}) do
    if byte_size(raw) <= 16 and Regex.match?(~r/\A[0-9]+\z/, raw) do
      case Integer.parse(raw) do
        {n, ""} when n >= low and n <= high -> {:ok, n}
        _ -> :error
      end
    else
      :error
    end
  end

  defp parse(raw, {:text, limit}) do
    if byte_size(raw) <= limit and String.valid?(raw), do: {:ok, raw}, else: :error
  end

  defp parse("true", :boolean), do: {:ok, true}
  defp parse("false", :boolean), do: {:ok, false}
  defp parse(_, :boolean), do: :error

  defp parse(raw, {:enum, values}) do
    case Enum.find(values, &(Atom.to_string(&1) == raw)) do
      nil -> :error
      value -> {:ok, value}
    end
  end

  defp invalid(name, reason) do
    path = if name, do: ["query", name], else: ["query"]
    {:error, %{code: :invalid_request, path: path, reason: reason}}
  end
end
