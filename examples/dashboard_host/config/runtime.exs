import Config

config :dashboard_host, DashboardHost.Endpoint,
  server: System.get_env("PHX_SERVER") in ["1", "true"],
  http: [ip: {127, 0, 0, 1}, port: String.to_integer(System.get_env("PORT", "4105"))]

mnesia_dir =
  if config_env() == :test do
    Path.join(
      System.tmp_dir!(),
      "loom-dashboard-test-#{System.pid()}-#{System.unique_integer([:positive])}"
    )
  else
    System.get_env("LOOM_MNESIA_DIR", Path.expand("data/loom"))
  end

config :mnesia, dir: String.to_charlist(mnesia_dir)

if limit = System.get_env("LOOM_BUDGET_MICROUNITS") do
  config :dashboard_host, budget_microunits: String.to_integer(limit)
end

if limit = System.get_env("LOOM_EVENT_HISTORY_LIMIT") do
  config :dashboard_host, event_history_limit: String.to_integer(limit)
end
