# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHost.ServiceResources do
  @moduledoc "Read-only catalog of explicit demo templates; no simulated Airlock resources."
  @behaviour Loom.ServiceResources

  @impl true
  def snapshot(context, _) do
    now = System.os_time(:millisecond)
    scope = DashboardHost.Demo.context().scope
    identity = Application.fetch_env!(:dashboard_host, :service_identity)
    # Templates are explicitly registered here, never inferred from run history.
    templates = [
      {"Product brief · Studio",
       "Draft a product brief, review its evidence and request approval.", "wait"},
      {"Release notes · September",
       "Turn release context into a reviewed, approved set of notes.", "wait"},
      {"Technical guide · Getting started",
       "Draft a technical guide and route it through review and approval.", "wait"},
      {"Research summary · Agent workflows",
       "Summarize research, inspect the draft and record a decision.", "wait"},
      {"Recovered draft · Outcome check",
       "Inspect an uncertain operation before continuing its workflow.", "uncertain"},
      {"Remote draft · Submitted work",
       "Track host-submitted work through review and acceptance.", "remote"}
    ]

    workflows =
      Enum.map(templates, fn {name, description, mode} ->
        definition = DashboardHost.Demo.definition(name, mode, :suspend)
        {:ok, digest} = Loom.Workflow.digest(definition)

        ids =
          if context.scope == scope do
            case Loom.list(DashboardHost.Loom, context,
                   search: definition.name,
                   limit: 5,
                   scan_limit: 1000
                 ) do
              {:ok, page} -> Enum.map(page.workflows, & &1.workflow_id)
              _ -> []
            end
          else
            []
          end

        %{
          scope: scope,
          registry_id: "demo/" <> definition.name,
          name: definition.name,
          description: description,
          step_count: length(definition.steps),
          gate_count: Enum.count(definition.steps, &(&1.kind == :gate)),
          definition_version: definition.definition_version,
          policy_version: definition.policy_version,
          definition_digest: digest,
          observed_at_unix_ms: now,
          operations:
            for(
              s <- definition.steps,
              s.kind == :operation,
              do: %{name: s.operation, version: s.operation_version}
            ),
          policy_refs: for(s <- definition.steps, s.kind == :gate, do: s.policy),
          input_schema: %{
            "type" => "object",
            "properties" => %{
              "title" => %{"type" => "string"},
              "mode" => %{"type" => "string"},
              "delay_ms" => %{"type" => "integer"}
            }
          },
          run_ids: ids
        }
      end)

    {:ok,
     %{
       schema_version: 1,
       observed_at_unix_ms: now,
       services: [Map.put(identity, :scope, scope)],
       workflows: workflows,
       sandboxes: Application.get_env(:dashboard_host, :sandbox_observations, [])
     }}
  end
end
