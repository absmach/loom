defmodule DashboardHost.ServiceResources do
  @moduledoc "Read-only catalog of explicit demo templates; no simulated Airlock resources."
  @behaviour Loom.ServiceResources

  @impl true
  def snapshot(context, _) do
    now = System.system_time(:millisecond)
    scope = DashboardHost.Demo.context().scope
    # Templates are explicitly registered here, never inferred from run history.
    definitions =
      for name <- ["Product brief · Studio", "Release notes · September"],
          do: DashboardHost.Demo.definition(name, "wait", :suspend)

    workflows =
      Enum.map(definitions, fn definition ->
        {:ok, digest} = Loom.Workflow.digest(definition)

        ids =
          if context.scope == scope do
            case Loom.list(DashboardHost.Loom, context,
                   search: definition.name,
                   limit: 8,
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
       services: [%{scope: scope, application_name: "Dashboard demo", environment: "Demo"}],
       workflows: workflows,
       sandboxes: Application.get_env(:dashboard_host, :sandbox_observations, [])
     }}
  end
end
