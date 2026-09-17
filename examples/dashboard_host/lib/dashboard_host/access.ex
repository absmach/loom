defmodule DashboardHost.Access do
  @behaviour Loom.Dashboard
  @impl true
  def resolve(%{"demo_user" => "operator"}) do
    {:ok,
     %{instance: DashboardHost.Loom, context: DashboardHost.Demo.context(), title: "Studio demo"}}
  end

  def resolve(_), do: {:error, :forbidden}

  @impl true
  def artifact_links(access, target) do
    case DashboardHost.Artifacts.fetch(access, target) do
      {:ok, _report} ->
        {:ok, [%{label: "Execution report · JSON", path: DashboardHost.Artifacts.path(target)}]}

      {:error, :not_found} ->
        {:ok, []}

      error ->
        error
    end
  end

  @impl true
  def actions(_, _) do
    if Application.get_env(:dashboard_host, :allow_actions, true),
      do: [
        :approve,
        :reject,
        :cancel,
        :reconcile,
        :cancel_effect,
        :resume,
        :retry,
        :schedule_retry,
        :cancel_retry
      ],
      else: []
  end

  @impl true
  def authorize_action(action, access, command) do
    cond do
      not Application.get_env(:dashboard_host, :allow_actions, true) ->
        {:error, :forbidden}

      Application.get_env(:dashboard_host, :receipt_failure, false) ->
        {:error, :unavailable}

      action in [
        :cancel,
        :reconcile,
        :cancel_effect,
        :resume,
        :retry,
        :schedule_retry,
        :cancel_retry
      ] ->
        :ok

      action in [:approve, :reject] ->
        {:ok, DashboardHost.Policy.receipt(access.context, command)}

      true ->
        {:error, :forbidden}
    end
  end
end
