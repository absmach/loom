import Config

case System.get_env("LOOM_STORAGE", if(config_env() == :test, do: "ets", else: "postgres")) do
  "postgres" ->
    tls =
      case System.get_env("LOOM_PG_TLS", "verify") do
        "verify" -> :verify
        "local" -> :local
        _ -> raise "LOOM_PG_TLS must be verify or local"
      end

    config :embedded_host,
      storage: :postgres,
      postgres: %{
        host: System.fetch_env!("LOOM_PG_HOST"),
        port: String.to_integer(System.get_env("LOOM_PG_PORT", "5432")),
        database: System.fetch_env!("LOOM_PG_DATABASE"),
        username: System.fetch_env!("LOOM_PG_USERNAME"),
        tls: tls,
        pool_size: 8
      }

  "ets" ->
    config :embedded_host, storage: :ets

  "mnesia" ->
    config :embedded_host, storage: :mnesia

    config :mnesia,
      dir: String.to_charlist(System.get_env("LOOM_MNESIA_DIR", Path.expand("data/loom")))

  _ ->
    raise "LOOM_STORAGE must be postgres, ets or mnesia"
end
