import Config

config :dashboard_host,
  storage: if(config_env() == :test, do: :ets, else: :mnesia),
  seed: config_env() != :test

config :dashboard_host, DashboardHost.Endpoint,
  adapter: Bandit.PhoenixAdapter,
  url: [host: "localhost"],
  check_origin: ["//localhost", "//127.0.0.1"],
  http: [ip: {127, 0, 0, 1}, port: 4105],
  secret_key_base: String.duplicate("loom-local-fixture-", 5),
  live_view: [signing_salt: "loom-demo"],
  pubsub_server: DashboardHost.PubSub,
  server: false

config :phoenix, :json_library, Jason
