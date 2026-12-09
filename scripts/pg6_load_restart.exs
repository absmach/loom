# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

Code.require_file("pg6_load_host.exs", __DIR__)
Logger.configure(level: :warning)
started = System.monotonic_time(:millisecond)
PG6.LoadHost.start()

try do
  {:ok, access} = DashboardHost.Access.resolve_target(%{"demo_user" => "operator"}, "studio")

  {:ok, page} =
    Loom.list(DashboardHost.Loom, access.context,
      limit: 50,
      include_execution: true,
      include_usage: true,
      scan_limit: 200_000,
      attempt_scan_limit: 200_000,
      execution_scan_limit: 200_000
    )

  expected = System.fetch_env!("LOOM_LOAD_EXPECTED") |> String.to_integer()
  ^expected = page.aggregate.total
  ^expected = page.aggregate.by_status.completed
  0 = page.aggregate.usage.total_usage_microunits
  :available = page.aggregate.execution.status
  result = %{ready_ms: System.monotonic_time(:millisecond) - started, total: expected}
  File.write!(System.fetch_env!("LOOM_LOAD_RESTART_REPORT"), Jason.encode!(result, pretty: true))
after
  PG6.LoadHost.stop()
end
