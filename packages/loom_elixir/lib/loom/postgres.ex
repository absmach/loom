defmodule Loom.Postgres do
  @moduledoc """
  Explicit PostgreSQL setup for host-owned Loom instances.

  Run `migrate/1` with a migration role during maintenance, then
  `grant_runtime/2` for the runtime role. Neither instance nor pool startup runs
  migrations. Start a finite, host-named pool with runtime credentials before
  starting instances with `storage: {:postgres, pool}`. Stop those instances
  before calling `stop_pool/1`; one pool may serve several distinct instance IDs.
  Pool names are trusted atoms, never values converted from customer input.

  Configuration follows `:loom_pg_config`: required `:host`, `:database`,
  `:username`, `:password` (binary or zero-arity secret callback); TLS verifies
  certificates by default. `tls: :local` is restricted to loopback fixtures.
  Never pass database configuration through dashboard or workflow commands.

  This is the staged PostgreSQL engine integration. Host effects/outbox helpers
  and migration of existing Mnesia data remain separate transition phases.
  """

  def migrate(config), do: :loom_pg_migrations.migrate(Map.new(config))
  def grant_runtime(config, role), do: :loom_pg_migrations.grant_runtime(Map.new(config), role)
  def start_pool(name, config), do: :loom_pg_pool.start(name, Map.new(config))
  def stop_pool(pool), do: :loom_pg_pool.stop(pool)
end
