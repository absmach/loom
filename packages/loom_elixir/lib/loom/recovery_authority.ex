# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.RecoveryAuthority do
  @moduledoc """
  Host administration for the independent PostgreSQL restore authority.

  Explicitly migrate a separate database, start its pool and call `initialize/3`
  before starting a new protected instance. Configure the instance with
  `recovery: %{module: :loom_recovery_pg, options: %{pool: pool, verifier: module,
  verifier_options: options}}`. The verifier implements `verify_recovery/4` and
  must derive its evidence from records outside the database being restored.
  Never restore or clone this authority alongside the engine database.
  """
  def initialize(instance_id, capacity, options),
    do: :loom_recovery_pg.initialize(instance_id, capacity, Map.new(options))
end
