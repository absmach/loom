# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.RunPreferences do
  @moduledoc false
  @columns [
    {"version", "Definition", :definition_version},
    {"elapsed", "Elapsed", :duration_ms},
    {"created", "Created", :created_at_unix_ms},
    {"updated", "Updated", :updated_at_unix_ms},
    {"finished", "Finished", :finished_at_unix_ms},
    {"policy", "Policy", :policy_version},
    {"revision", "Revision", :revision},
    {"deadline", "Deadline", :deadline_unix_ms}
  ]
  @defaults ~w(version elapsed created)
  @keys ~w(view q status from to columns)

  def catalog, do: @columns

  # Hosts can narrow the public summary fields offered as optional columns.
  # Never run callbacks per row or interpret browser values as field/atom names.
  def allowed(resolver, access) do
    if function_exported?(resolver, :run_columns, 1) do
      case resolver.run_columns(access) do
        ids when is_list(ids) -> Enum.filter(@columns, fn {id, _, _} -> id in ids end)
        _ -> []
      end
    else
      @columns
    end
  rescue
    _ -> []
  catch
    _, _ -> []
  end

  def columns(nil, allowed), do: columns(Enum.join(@defaults, ","), allowed)

  def columns(value, allowed) when is_binary(value) and byte_size(value) <= 128 do
    requested = String.split(value, ",")
    for {id, _, _} = column <- allowed, id in requested, do: column
  end

  def columns(_, allowed), do: columns(nil, allowed)
  def encode([]), do: "none"
  def encode(columns), do: Enum.map_join(columns, ",", &elem(&1, 0))

  def portable(params, allowed) when is_map(params) do
    params
    |> Map.take(@keys)
    |> Enum.filter(fn {key, value} ->
      is_binary(value) and String.valid?(value) and
        byte_size(value) <= if(key == "q", do: 256, else: 128)
    end)
    |> Map.new()
    |> Map.put("columns", encode(columns(params["columns"], allowed)))
    |> Map.put("view", Loom.Dashboard.RunsView.resolve(Map.take(params, ["view"])))
  end

  def portable(_, allowed), do: portable(%{}, allowed)

  def namespace(base, access) do
    # Only a digest reaches the browser. No authority references or tokens are saved.
    {base, access.instance, access.context[:scope], get_in(access.context, [:actor, :id])}
    |> :erlang.term_to_binary()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.url_encode64(padding: false)
  end
end
