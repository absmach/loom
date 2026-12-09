# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.Catalogue do
  @moduledoc false
  # The workflow versions a credential may start: the host's own (`:workflows`) and
  # those deployed to the instance (`Loom.Deployments`). The host's win.

  @doc "The definition of a version, as `{:ok, definition}`, `{:error, :forbidden}` or `{:error, :unknown_workflow}`."
  def fetch(config, principal, {name, version} = key)
      when is_binary(name) and is_binary(version) do
    with true <- granted?(principal, key) || {:error, :forbidden},
         :error <- Map.fetch(config.workflows, key),
         :error <- Loom.Deployments.fetch(config.instance, key),
         do: {:error, :unknown_workflow}
  end

  def fetch(_, _, _), do: {:error, :invalid_request}

  @doc "The versions a credential may start, as sorted `{key, definition}`."
  def all(config, principal) do
    deployed = Map.keys(Loom.Deployments.active(config.instance))

    for key <- Enum.sort(Enum.uniq(Map.keys(config.workflows) ++ deployed)),
        {:ok, definition} <- [fetch(config, principal, key)],
        do: {key, definition}
  end

  defp granted?(%{workflows: :all}, _), do: true
  defp granted?(%{workflows: workflows}, key), do: key in workflows
end
