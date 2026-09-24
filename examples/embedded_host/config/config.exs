import Config
config :embedded_host, storage: if(config_env() == :test, do: :ets, else: :postgres)
