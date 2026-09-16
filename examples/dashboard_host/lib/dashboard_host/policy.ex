defmodule DashboardHost.Policy do
  @behaviour Loom.Authorization
  def authorize(
        action,
        %{
          scope: %{application: "dashboard-demo", tenant: "demo"},
          actor: %{authority_ref: "fixture-grant"}
        },
        resource,
        _
      ) do
    cond do
      action in [:read, :list] and not Application.get_env(:dashboard_host, :allow_reads, true) ->
        :deny

      action == :gate_decision ->
        if resource.command.receipt_ref == "fixture-receipt", do: :allow, else: :deny

      true ->
        :allow
    end
  end

  def authorize(_, _, _, _), do: :deny
end
