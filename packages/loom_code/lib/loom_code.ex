# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Code do
  @moduledoc """
  Coding workflows built on the public Loom SDK. The host owns supervision and
  authorization. This application has no private scheduler or workflow database.
  """

  def child_spec(options) do
    Loom.child_spec(instance_options(options))
  end

  def start_link(options), do: Loom.start_link(instance_options(options))

  @doc "Builds native instance configuration from trusted host settings."
  def instance_options(options) do
    options = Map.new(options)
    config = Loom.Code.Config.new!(Map.fetch!(options, :coding))
    authority = Map.fetch!(options, :authorization)

    options
    |> Map.drop([:coding])
    |> Map.put(:operations, Loom.Code.Workflow.operations(config))
    |> Map.put(:authorization, %{
      module: Loom.Code.Policy,
      options: %{
        host: authority,
        receipt_key: config.receipt_key,
        repositories: Map.keys(config.repositories)
      }
    })
  end

  @doc "Submits a coding objective. Repository IDs resolve through host configuration."
  def submit(instance, context, command_id, repository, objective, options \\ []) do
    workflow = Loom.Code.Workflow.definition(options)

    command =
      Loom.Workflow.submission(workflow, command_id, command_id, %{
        "repository" => repository,
        "objective" => objective
      })

    Loom.submit(instance, context, command)
  end

  defdelegate get(instance, context, id), to: Loom
  defdelegate list(instance, context, options), to: Loom
  defdelegate events(instance, context, id, options), to: Loom
  defdelegate decide_gate(instance, context, command), to: Loom
  defdelegate cancel(instance, context, command), to: Loom
end
