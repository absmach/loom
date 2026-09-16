import Config
# Keep node identity and the storage directory stable across durable restarts.
config :mnesia,
  dir: String.to_charlist(System.get_env("LOOM_MNESIA_DIR", Path.expand("data/loom")))
