Code.require_file("../scripts/database.exs", __DIR__)

ExUnit.start(
  exclude:
    if(Application.get_env(:dashboard_host, :budget_microunits), do: [], else: [:budget]) ++
      if(Application.get_env(:dashboard_host, :event_history_limit), do: [], else: [:retention]) ++
      if(Application.fetch_env!(:dashboard_host, :storage) == :postgres,
        do: [],
        else: [:postgres]
      )
)

if Application.fetch_env!(:dashboard_host, :storage) == :postgres do
  false = :mnesia.system_info(:is_running) == :yes
  ExUnit.after_suite(fn _ -> Application.stop(:dashboard_host) end)
else
  ExUnit.after_suite(fn _ ->
    dir = Application.fetch_env!(:mnesia, :dir) |> List.to_string()

    if String.starts_with?(Path.basename(dir), "loom-dashboard-test-") do
      Application.stop(:dashboard_host)
      Application.stop(:mnesia)
      File.rm_rf!(dir)
    end
  end)
end
