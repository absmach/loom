defmodule DashboardHost.Application do
  use Application
  @impl true
  def start(_, _) do
    # Storage installs the configured (or imported) authority before instances start.
    Application.delete_env(:dashboard_host, :receipt_key)

    :ok = DashboardHost.Service.load_folder!()
    folder = DashboardHost.Service.folder().instance

    entry = %{
      module: DashboardHost.Operation,
      options: %{},
      effect: :read_only,
      reserve_microunits: 0
    }

    budget =
      case Application.get_env(:dashboard_host, :budget_microunits) do
        nil -> []
        limit -> [budget_microunits: limit]
      end

    history =
      case Application.get_env(:dashboard_host, :event_history_limit) do
        nil -> []
        limit -> [event_history_limit: limit]
      end

    # LOOM_RESTART_RECOVERY, else the workflows folder's operations.json.
    recovery =
      case Application.get_env(:dashboard_host, :restart_recovery) do
        nil -> Keyword.take(folder, [:restart_recovery])
        mode -> [restart_recovery: mode]
      end

    children =
      [
        DashboardHost.Storage,
        {Phoenix.PubSub, name: DashboardHost.PubSub},
        {Task.Supervisor, name: DashboardHost.Fixtures},
        DashboardHost.Storage.instance(
          [
            id: "dashboard-demo",
            name: DashboardHost.Loom,
            capacity: Application.get_env(:dashboard_host, :capacity, %{}),
            authorization: %{module: DashboardHost.Policy, options: %{}},
            activity: %{module: DashboardHost.Redactor, options: %{}},
            telemetry: true,
            service_resources: %{module: DashboardHost.ServiceResources, options: %{}},
            executor_inventory: %{module: DashboardHost.ExecutorInventory, options: %{}},
            remote:
              Map.merge(
                %{recovery: :reattach, max_outstanding: 64},
                Keyword.get(folder, :remote, %{})
              ),
            operations:
              Map.merge(
                %{
                  {"fixture.repair_assess", "1"} => %{
                    entry
                    | module: DashboardHost.RepairOperation
                  },
                  {"fixture.repair_apply", "1"} => %{
                    entry
                    | module: DashboardHost.RepairOperation
                  },
                  {"fixture.draft", "1"} => entry,
                  {"fixture.review", "1"} => entry,
                  {"fixture.ask", "1"} =>
                    %{
                      entry
                      | module: DashboardHost.AskOperation
                    }
                    |> Map.put(:journaled, true),
                  {"fixture.effect", "1"} => %{
                    entry
                    | effect: :idempotent_mutation,
                      reserve_microunits: 20
                  },
                  {"fixture.remote", "1"} => %{
                    module: DashboardHost.RemoteOperation,
                    options: %{},
                    effect: :idempotent_mutation,
                    dispatch: :submit,
                    reserve_microunits: 20
                  }
                },
                DashboardHost.Service.operations()
              )
          ] ++
            budget ++
            history ++
            recovery ++
            Keyword.take(folder, [:rate_limits, :circuit_breakers])
        ),
        Supervisor.child_spec(
          {Loom,
           [
             id: "dashboard-sandbox",
             name: DashboardHost.Sandbox,
             storage: :ets,
             authorization: %{module: DashboardHost.Policy, options: %{}},
             telemetry: true,
             operations: %{{"fixture.draft", "1"} => entry, {"fixture.review", "1"} => entry}
           ]},
          id: DashboardHost.Sandbox
        ),
        DashboardHost.EffectReceipts,
        DashboardHost.Endpoint
      ] ++ DashboardHost.Service.children()

    with {:ok, pid} <-
           Supervisor.start_link(children,
             strategy: :one_for_one,
             auto_shutdown:
               if(DashboardHost.Storage.postgres?(), do: :any_significant, else: :never),
             name: DashboardHost.Supervisor
           ) do
      if Application.get_env(:dashboard_host, :seed) do
        DashboardHost.Demo.seed()
        DashboardHost.Demo.seed_navigation()
      end

      {:ok, pid}
    end
  end
end
