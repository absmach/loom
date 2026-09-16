defmodule DashboardHost.Application do
  use Application
  @impl true
  def start(_, _) do
    entry = %{module: DashboardHost.Operation, options: %{}, effect: :read_only}

    children = [
      {Phoenix.PubSub, name: DashboardHost.PubSub},
      {Task.Supervisor, name: DashboardHost.Fixtures},
      {Loom,
       id: "dashboard-demo",
       name: DashboardHost.Loom,
       storage: Application.fetch_env!(:dashboard_host, :storage),
       authorization: %{module: DashboardHost.Policy, options: %{}},
       operations: %{{"fixture.draft", "1"} => entry, {"fixture.review", "1"} => entry}},
      DashboardHost.Endpoint
    ]

    with {:ok, pid} <-
           Supervisor.start_link(children, strategy: :one_for_one, name: DashboardHost.Supervisor) do
      if Application.get_env(:dashboard_host, :seed), do: DashboardHost.Demo.seed()
      {:ok, pid}
    end
  end
end
