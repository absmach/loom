# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.ExecutorInventory do
  @moduledoc """
  Host-owned, read-only executor observations. Configure `executor_inventory:` with
  `%{module: Provider, options: %{}, stale_after_ms: 30_000}` on the Loom instance.

  `snapshot/2` receives trusted query context and private provider options. Return
  `{:ok, %{schema_version: 1, observed_at_unix_ms: ms, executors: [...]}}`.
  Each row requires `executor_id`, `name`, exact `scope` and `health` (`:healthy`,
  `:degraded`, `:unhealthy`, `:unknown`). Optional `observed_at_unix_ms`, `active`
  and finite `max_concurrency` omit unknown values. Optional `connectivity` is
  `:connected`, `:disconnected` or `:unknown`; `eligible_operations` is a list of
  name/version maps (at most 64), and `capabilities` contains up to 32 host-declared
  labels. Missing or stale reports have unknown current connectivity, placement
  eligibility and capabilities. Connectivity does not imply placement eligibility;
  capability labels do not establish isolation or network enforcement. Times/counts are nonnegative
  JSON-safe integers. At most 128 rows / 64 KiB; duplicate scope/ID or extra fields
  invalidate the whole response. Do not include endpoints, credentials or handles.

  The callback runs outside store transactions, with a 250 ms worker deadline and
  an 8 MiB heap limit on a 64-bit VM. Reads do not execute, inspect or cancel jobs.
  Serve maintained observations promptly; production hosts should cache probes and
  own their rate limits, authentication, identity lifecycle and clock discipline.
  Collection/per-executor authority is enforced by the engine on every query.
  This is an observation contract, not a worker registration or scheduling API.
  """
  @callback snapshot(context :: map(), options :: map()) :: {:ok, map()} | {:error, term()}
end
