# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.Deployments do
  @moduledoc """
  Deploying workflows over HTTP (`deployments: true` on `Loom.Server`), so that an
  agent can write a workflow, deploy it and run it without the server's files.

  - `POST /v1/deployments` `{"workflows": [definition, ...], "operations": {...},
    "dry_run": false}`
  - `POST /v1/deployments/retire` `{"workflows": [["name", "version"], ...],
    "operations": [["name", "version"], ...], "dry_run": false}`
  - `GET /v1/deployments` and `GET /v1/deployments/:name/:version`

  Deploying needs the operator role and the policy's `:manage_deployments`; the rules
  are those of `Loom.Deployments`. Operations use the settings of `operations.json`
  (`Loom.Server.Folder`) except `http`: an operation deployed here is always run by
  workers. Which addresses the server itself calls, and with which secrets, stays with
  whoever controls its files.
  """
  alias Loom.Server.Folder

  @source "api"
  @max_workflows 100

  @doc "What is deployed, and what became of the served folder, if any."
  def list(config, principal) do
    with {:ok, list} <- Loom.Deployments.list(config.instance, principal.context) do
      {:ok, Map.put(list, :folder, Loom.Server.LiveFolder.status(config.instance))}
    end
  end

  def get(config, principal, name, version),
    do: Loom.Deployments.get(config.instance, principal.context, name, version)

  def deploy(config, principal, body) do
    with true <- only?(body, ~w(workflows operations dry_run)) || invalid(),
         workflows when is_list(workflows) and length(workflows) <= @max_workflows <-
           Map.get(body, "workflows", []),
         settings when is_map(settings) <- Map.get(body, "operations", %{}),
         dry_run when is_boolean(dry_run) <- Map.get(body, "dry_run", false),
         true <- (workflows != [] or settings != %{}) || invalid(),
         {:ok, definitions} <- definitions(workflows),
         {:ok, operations} <- operations(settings) do
      Loom.Deployments.deploy(config.instance, principal.context, @source, definitions,
        operations: operations,
        default: Folder.default(),
        dry_run: dry_run
      )
    else
      {:error, _} = error -> error
      _ -> invalid()
    end
  end

  def retire(config, principal, body) do
    with true <- only?(body, ~w(workflows operations dry_run)) || invalid(),
         {:ok, workflows} <- keys(Map.get(body, "workflows", [])),
         {:ok, operations} <- keys(Map.get(body, "operations", [])),
         true <- (workflows != [] or operations != []) || invalid(),
         dry_run when is_boolean(dry_run) <- Map.get(body, "dry_run", false) do
      Loom.Deployments.retire(config.instance, principal.context, @source, workflows,
        operations: operations,
        dry_run: dry_run
      )
    else
      {:error, _} = error -> error
      _ -> invalid()
    end
  end

  # Every definition is checked, so one answer names all mistakes.
  defp definitions(workflows) do
    decoded =
      workflows
      |> Enum.with_index()
      |> Enum.map(fn {workflow, index} ->
        with true <- is_map(workflow),
             {:ok, definition} <- Loom.Authoring.decode(Jason.encode!(workflow)) do
          {:ok, definition}
        else
          false ->
            {:error, %{kind: :workflow, index: index, problem: :not_an_object}}

          {:error, diagnostics} ->
            {:error,
             %{kind: :workflow, index: index, problem: :invalid_definition, detail: diagnostics}}
        end
      end)

    case for {:error, problem} <- decoded, do: problem do
      [] -> {:ok, for({:ok, definition} <- decoded, do: definition)}
      problems -> refused(problems)
    end
  end

  defp operations(settings) do
    case Enum.find(settings, fn {_, entry} -> is_map(entry) and Map.has_key?(entry, "http") end) do
      nil ->
        {:ok, Folder.configured(settings)}

      {key, _} ->
        refused([%{kind: :operation, operation: key, problem: :http_needs_operations_json}])
    end
  rescue
    # The message names the setting and what it must be.
    error in ArgumentError ->
      refused([
        %{kind: :operation, problem: :invalid_setting, message: Exception.message(error)}
      ])
  end

  defp keys(keys) when is_list(keys) do
    if Enum.all?(keys, &match?([n, v] when is_binary(n) and is_binary(v), &1)),
      do: {:ok, Enum.map(keys, &List.to_tuple/1)},
      else: invalid()
  end

  defp keys(_), do: invalid()

  defp only?(body, fields), do: Map.keys(body) -- fields == []
  defp invalid, do: {:error, %{code: :invalid_request}}
  defp refused(problems), do: {:error, %{code: :deployment_refused, problems: problems}}
end
