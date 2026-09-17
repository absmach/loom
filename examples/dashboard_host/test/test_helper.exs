ExUnit.start()

ExUnit.after_suite(fn _ ->
  dir = Application.fetch_env!(:mnesia, :dir) |> List.to_string()

  if String.starts_with?(Path.basename(dir), "loom-dashboard-test-") do
    Application.stop(:dashboard_host)
    Application.stop(:mnesia)
    File.rm_rf!(dir)
  end
end)
