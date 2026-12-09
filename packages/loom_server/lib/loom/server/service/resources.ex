# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.Service.Resources do
  @moduledoc """
  What the durable server reports about itself: its name and environment, and the
  deployed workflows with their latest runs (`Loom.ServiceResources`).
  """
  @behaviour Loom.ServiceResources

  # A report holds at most 64 workflows, 32 run links and 64 KiB.
  @workflows 64
  @runs 32
  @bytes 60_000

  @impl true
  def snapshot(context, %{instance: instance} = options) do
    with {:ok, %{workflows: deployed}} <- Loom.Deployments.list(instance, context) do
      now = System.os_time(:millisecond)

      runs =
        case Loom.list(instance, context, limit: @runs, totals: false) do
          {:ok, page} ->
            Enum.group_by(page.workflows, &{&1.name, &1.definition_version}, & &1.workflow_id)

          _ ->
            %{}
        end

      # With more than fit, those deployed last.
      rows =
        deployed
        |> Enum.sort_by(& &1.deployed_at_unix_ms, :desc)
        |> Enum.take(@workflows)
        |> Enum.sort_by(&{&1.name, &1.version})
        |> Enum.flat_map(&row(instance, &1, runs, context.scope, now))

      {:ok,
       %{
         schema_version: 1,
         observed_at_unix_ms: now,
         services: [
           %{
             scope: context.scope,
             application_name: options.application_name,
             environment: options.environment
           }
         ],
         workflows: fit(rows),
         sandboxes: []
       }}
    end
  end

  defp row(instance, %{name: name, version: version} = deployed, runs, scope, now) do
    case Loom.Deployments.fetch(instance, {name, version}) do
      {:ok, definition} ->
        [
          Map.merge(Map.take(definition, [:description, :input_schema]), %{
            scope: scope,
            registry_id: name,
            name: name,
            definition_version: version,
            policy_version: definition.policy_version,
            definition_digest: deployed.definition_digest,
            observed_at_unix_ms: now,
            step_count: length(definition.steps),
            gate_count: Enum.count(definition.steps, &(&1.kind == :gate)),
            operations:
              for(
                {name, version} <- Loom.Deployments.operations(definition),
                do: %{name: name, version: version}
              ),
            policy_refs: [],
            run_ids: Enum.take(Map.get(runs, {name, version}, []), 16)
          })
        ]

      # Retired since the list was read.
      :error ->
        []
    end
  end

  # Leaves out the largest parts first; every workflow stays listed.
  defp fit(rows) do
    Enum.reduce_while(
      [
        & &1,
        &Map.delete(&1, :input_schema),
        &%{&1 | operations: []},
        &Map.delete(&1, :description)
      ],
      rows,
      fn shorten, rows ->
        rows = Enum.map(rows, shorten)
        if byte_size(Jason.encode!(rows)) <= @bytes, do: {:halt, rows}, else: {:cont, rows}
      end
    )
  end
end
