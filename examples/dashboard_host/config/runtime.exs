import Config

config :dashboard_host, DashboardHost.Endpoint,
  server: System.get_env("PHX_SERVER") in ["1", "true"],
  http: [ip: {127, 0, 0, 1}, port: String.to_integer(System.get_env("PORT", "4105"))]

# PostgreSQL is the normal runtime. Legacy fixtures must select Mnesia explicitly.
case System.get_env("LOOM_STORAGE", "postgres") do
  "postgres" ->
    tls =
      case System.get_env("LOOM_PG_TLS", "verify") do
        "verify" -> :verify
        "local" -> :local
        _ -> raise "LOOM_PG_TLS must be verify or local"
      end

    config :dashboard_host,
      storage: :postgres,
      postgres_password_file: System.get_env("LOOM_PG_PASSWORD_FILE"),
      postgres: %{
        host: System.fetch_env!("LOOM_PG_HOST"),
        port: String.to_integer(System.get_env("LOOM_PG_PORT", "5432")),
        database: System.fetch_env!("LOOM_PG_DATABASE"),
        username: System.fetch_env!("LOOM_PG_USERNAME"),
        tls: tls,
        pool_size: 8
      }

  "mnesia" ->
    config :dashboard_host, storage: :mnesia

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

  _ ->
    raise "LOOM_STORAGE must be postgres or mnesia"
end

if limit = System.get_env("LOOM_BUDGET_MICROUNITS") do
  config :dashboard_host, budget_microunits: String.to_integer(limit)
end

if limit = System.get_env("LOOM_EVENT_HISTORY_LIMIT") do
  config :dashboard_host, event_history_limit: String.to_integer(limit)
end

config :dashboard_host, receipt_key_file: System.get_env("LOOM_RECEIPT_KEY_FILE")

case System.get_env("LOOM_DEMO_SEED", "false") do
  "true" -> config :dashboard_host, seed: true
  "false" -> config :dashboard_host, seed: false
  _ -> raise "LOOM_DEMO_SEED must be true or false"
end
