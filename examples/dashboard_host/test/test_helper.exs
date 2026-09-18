ExUnit.start(
  exclude:
    if(Application.get_env(:dashboard_host, :budget_microunits), do: [], else: [:budget]) ++
      if(Application.get_env(:dashboard_host, :event_history_limit), do: [], else: [:retention])
)

ExUnit.after_suite(fn _ ->
  dir = Application.fetch_env!(:mnesia, :dir) |> List.to_string()

  if String.starts_with?(Path.basename(dir), "loom-dashboard-test-") do
    Application.stop(:dashboard_host)
    Application.stop(:mnesia)
    File.rm_rf!(dir)
  end
end)
