# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.Authoring do
  @moduledoc false
  alias Loom.Authoring

  def init(config) do
    true = map_size(config.workflows) <= 256
    contracts = Map.get(config, :operation_contracts, %{})
    true = is_map(contracts) and map_size(contracts) <= 256

    for {{name, version}, contract} <- contracts do
      true = is_binary(name) and is_binary(version) and is_map(contract)
      true = Map.keys(contract) -- ~w(description input_schema output_schema) == []
      true = is_binary(contract["description"]) and byte_size(contract["description"]) <= 512
      true = Authoring.Schema.valid_contract?(contract["input_schema"])
      true = Authoring.Schema.valid_contract?(contract["output_schema"])
      true = byte_size(Jason.encode!(contract)) <= 8192
    end

    config
  end

  def catalogue(config, principal, options) do
    with {:ok, rows} <- rows(config, principal) do
      # Cursor membership includes current authority's filtered content and identity.
      digest =
        :crypto.hash(:sha256, :erlang.term_to_binary({principal.context, rows}, [:deterministic]))
        |> Base.url_encode64(padding: false)

      limit = Keyword.get(options, :limit, 20)

      with {:ok, offset} <- offset(Keyword.get(options, :cursor, ""), digest) do
        page = Enum.slice(rows, offset, limit)
        more = offset + length(page) < length(rows)

        {:ok,
         %{
           schema_version: 1,
           profile: "workflow-v1",
           entries: page,
           has_more: more,
           next_cursor:
             if(more, do: digest <> ":" <> Integer.to_string(offset + length(page)), else: nil)
         }}
      end
    end
  end

  def validate(config, principal, body) do
    if Map.keys(body) -- ["definition"] == [] and is_map(body["definition"]) do
      with {:ok, rows} <- rows(config, principal) do
        contracts = for %{kind: "operation"} = row <- rows, do: stringify(row)
        report = Authoring.validate(body["definition"], contracts)
        {:ok, Map.put(report, :checks, "structure_and_visible_catalogue")}
      end
    else
      {:error, %{code: :invalid_request}}
    end
  end

  defp rows(config, principal) do
    with {:ok, %{entries: operations}} <- Authoring.catalogue(config.instance, principal.context) do
      contracts = Map.get(config, :operation_contracts, %{})

      operations =
        Enum.map(operations, fn entry ->
          Map.merge(entry, %{
            kind: "operation",
            contract: Map.get(contracts, {entry.operation, entry.version}) || entry[:contract]
          })
        end)

      workflows =
        for {_, definition} <- Loom.Server.Catalogue.all(config, principal),
            Authoring.visible_workflow?(config.instance, principal.context, definition) do
          {:ok, digest} = Loom.Workflow.digest(definition)

          %{
            kind: "workflow",
            name: definition.name,
            version: definition.definition_version,
            definition_digest: digest
          }
        end

      {:ok, operations ++ workflows}
    end
  end

  defp stringify(row) do
    row
    |> Map.drop([:contract])
    |> Map.new(fn {k, v} -> {to_string(k), v} end)
    |> Map.merge(row.contract || %{})
  end

  defp offset("", _), do: {:ok, 0}

  defp offset(cursor, digest) do
    case String.split(cursor, ":") do
      [^digest, number] ->
        case Integer.parse(number) do
          {offset, ""} when offset >= 0 -> {:ok, offset}
          _ -> {:error, %{code: :stale_cursor}}
        end

      _ ->
        {:error, %{code: :stale_cursor}}
    end
  end
end
