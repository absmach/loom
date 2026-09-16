defmodule DashboardHost.Access do
  @behaviour Loom.Dashboard
  def resolve(%{"demo_user" => "operator"}) do
    {:ok,
     %{instance: DashboardHost.Loom, context: DashboardHost.Demo.context(), title: "Studio demo"}}
  end

  def resolve(_), do: {:error, :forbidden}
end
