# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

# Step 2 check on the launcher's isolated database; no workflows or HTTP server.
Logger.configure(level: :emergency)
:postgres = Application.fetch_env!(:dashboard_host, :storage)
false = Application.fetch_env!(:dashboard_host, :seed)
nil = System.get_env("LOOM_PG_PASSWORD")
nil = System.get_env("LOOM_PG_ADMIN_PASSWORD")

case System.argv() do
  ["reject"] ->
    {:error, _} = Application.ensure_all_started(:dashboard_host)
    nil = Process.whereis(DashboardHost.Loom)
    nil = Process.whereis(:dashboard_host_postgres)
    false = :mnesia in Enum.map(Application.started_applications(), &elem(&1, 0))
    IO.puts("PREVIEW_RUNTIME_REJECTED")

  ["accept"] ->
    {:ok, _} = Application.ensure_all_started(:dashboard_host)
    {:postgres, pool} = DashboardHost.Storage.backend()
    %{store: {:loom_store_pg, _}} = :loom_instance.dependencies(DashboardHost.Loom)
    false = :mnesia in Enum.map(Application.started_applications(), &elem(&1, 0))

    {:ok, _, [{"loom_runtime", 0}]} =
      :loom_pg_pool.with_connection(pool, fn connection ->
        :loom_pg_connection.query(
          connection,
          "SELECT current_user, (SELECT count(*) FROM loom.workflows)",
          []
        )
      end)

    receipt = DashboardHost.Policy.receipt(%{actor: "step2"}, %{command_id: "restart-check"})
    IO.puts("PREVIEW_RUNTIME_READY receipt=" <> receipt)
    :ok = Application.stop(:dashboard_host)
    nil = Process.whereis(:dashboard_host_postgres)
end
