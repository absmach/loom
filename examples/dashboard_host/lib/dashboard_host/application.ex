defmodule DashboardHost.Application do
  use Application
  @impl true
  def start(_, _) do
    # Fixture-only receipt authority. Real hosts persist their decision receipts.
    Application.put_env(:dashboard_host, :receipt_key, :crypto.strong_rand_bytes(32))
    entry = %{module: DashboardHost.Operation, options: %{}, effect: :read_only}

    children = [
      {Phoenix.PubSub, name: DashboardHost.PubSub},
      {Task.Supervisor, name: DashboardHost.Fixtures},
      {Loom,
       id: "dashboard-demo",
       name: DashboardHost.Loom,
       storage: Application.fetch_env!(:dashboard_host, :storage),
       capacity: Application.get_env(:dashboard_host, :capacity, %{}),
       authorization: %{module: DashboardHost.Policy, options: %{}},
       activity: %{module: DashboardHost.Redactor, options: %{}},
       operations: %{
         {"fixture.draft", "1"} => entry,
         {"fixture.review", "1"} => entry,
         {"fixture.effect", "1"} => %{entry | effect: :idempotent_mutation},
         {"fixture.remote", "1"} => %{
           module: DashboardHost.RemoteOperation,
           options: %{},
           effect: :idempotent_mutation,
           dispatch: :submit
         }
       }},
      DashboardHost.EffectReceipts,
      DashboardHost.Endpoint
    ]

    with {:ok, pid} <-
           Supervisor.start_link(children, strategy: :one_for_one, name: DashboardHost.Supervisor) do
      if Application.get_env(:dashboard_host, :seed), do: DashboardHost.Demo.seed()
      {:ok, pid}
    end
  end
end
