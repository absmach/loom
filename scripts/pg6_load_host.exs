# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

# A non-coding host using the shipped engine/SDK/dashboard and deterministic operations.
Code.require_file("pg6_database.exs", __DIR__)

defmodule PG6.LoadOperation do
  @behaviour Loom.Operation
  def execute(envelope, _options) do
    workflow = envelope.input["workflow"]
    Process.sleep(workflow["delay_ms"] || 0)

    result =
      Loom.Operation.result(envelope, :completed, %{"padding" => String.duplicate("o", 2034)})

    DashboardHost.Operation.with_usage(envelope, result)
  end
end

defmodule PG6.LoadHost do
  def start do
    Application.put_env(:loom_dashboard, :collection_options,
      page_size: 50,
      scan_limit: 200_000,
      attempt_scan_limit: 200_000,
      execution_scan_limit: 200_000
    )

    for app <- [:loom_dashboard, :bandit], do: {:ok, _} = Application.ensure_all_started(app)
    Application.put_env(:dashboard_host, :receipt_key, String.duplicate("pg6-fixture", 4))
    {:ok, pool} = Loom.Postgres.start_pool(:pg6_load_pool, PG6.Database.config())
    :persistent_term.put(:pg6_load_pool, pool)
    entry = %{module: PG6.LoadOperation, options: %{}, effect: :read_only, reserve_microunits: 0}

    {:ok, supervisor} =
      Supervisor.start_link(
        [
          {Phoenix.PubSub, name: DashboardHost.PubSub},
          {Loom,
           [
             id: "dashboard-demo",
             name: DashboardHost.Loom,
             storage: {:postgres, pool},
             capacity: %{max_workers: 4},
             budget_microunits: 1_000_000,
             telemetry: true,
             authorization: %{module: DashboardHost.Policy, options: %{}},
             activity: %{module: DashboardHost.Redactor, options: %{}},
             operations: %{{"fixture.draft", "1"} => entry, {"fixture.review", "1"} => entry}
           ]},
          DashboardHost.Endpoint
        ],
        strategy: :one_for_one
      )

    :persistent_term.put(:pg6_load_supervisor, supervisor)
    false = :mnesia in Enum.map(Application.started_applications(), &elem(&1, 0))
    %{store: {:loom_store_pg, _}} = :loom_instance.dependencies(DashboardHost.Loom)
  end

  def stop do
    Supervisor.stop(:persistent_term.get(:pg6_load_supervisor))
    Loom.Postgres.stop_pool(:persistent_term.get(:pg6_load_pool))
  end
end
