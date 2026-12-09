# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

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

  PostgreSQL is the only durable backend. Effects and outbox helpers can use a
  separate migrated pool. Legacy migration is an explicit offline tool operation.
  """

  @doc "Advisory candidate probe; true does not grant ownership or permission to dispatch."
  def owner_available?(config, instance_id),
    do: :loom_pg_owner.available(Map.new(config), instance_id)

  @doc "Whether `config` is a complete, safe database configuration. Opens nothing."
  def valid_config?(config), do: match?({:ok, _}, :loom_pg_config.validate(Map.new(config)))

  def migrate(config), do: :loom_pg_migrations.migrate(Map.new(config))
  def grant_runtime(config, role), do: :loom_pg_migrations.grant_runtime(Map.new(config), role)
  def start_pool(name, config), do: :loom_pg_pool.start(name, Map.new(config))
  def stop_pool(pool), do: :loom_pg_pool.stop(pool)
end
