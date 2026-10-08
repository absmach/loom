import Config

config :dashboard_host, :service_identity, %{
  application_name: System.get_env("LOOM_APPLICATION_NAME", "Dashboard demo"),
  environment: System.get_env("LOOM_ENVIRONMENT", "Demo")
}

{:ok, http_ip} =
  System.get_env("LOOM_HTTP_IP", "127.0.0.1") |> String.to_charlist() |> :inet.parse_address()

config :dashboard_host, DashboardHost.Endpoint,
  server: System.get_env("PHX_SERVER") in ["1", "true"],
  http: [ip: http_ip, port: String.to_integer(System.get_env("PORT", "4105"))]

if port = System.get_env("LOOM_SERVICE_PORT") do
  # The local Compose profile only exposes durable workspaces.
  config :dashboard_host, hidden_workspaces: ["sandbox"]

  config :dashboard_host, :service,
    http: [ip: http_ip, port: String.to_integer(port)],
    app_token_file: System.fetch_env!("LOOM_APP_TOKEN_FILE"),
    worker_token_file: System.fetch_env!("LOOM_WORKER_TOKEN_FILE")
end

if file = System.get_env("LOOM_SESSION_KEY_FILE") do
  config :dashboard_host, DashboardHost.Endpoint,
    secret_key_base: file |> File.read!() |> String.trim()
end

# PostgreSQL is the durable runtime.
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
      postgres:
        Map.merge(
          %{
            host: System.fetch_env!("LOOM_PG_HOST"),
            port: String.to_integer(System.get_env("LOOM_PG_PORT", "5432")),
            database: System.fetch_env!("LOOM_PG_DATABASE"),
            username: System.fetch_env!("LOOM_PG_USERNAME"),
            tls: tls,
            pool_size: 8
          },
          if(ca = System.get_env("LOOM_PG_CA_FILE"), do: %{cacertfile: ca}, else: %{})
        )

  _ ->
    raise "LOOM_STORAGE must be postgres"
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
