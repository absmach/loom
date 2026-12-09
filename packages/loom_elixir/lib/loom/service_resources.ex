# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.ServiceResources do
  @moduledoc """
  Optional read-only host service catalogs. Configure `service_resources:` on a
  Loom instance with `%{module: Provider, options: %{}, stale_after_ms: 30_000}`.
  Query through `Loom.resources/2`. This does not register or deploy workflows.

  Return `{:ok, %{schema_version: 1, observed_at_unix_ms: ms, services: [],
  workflows: [], sandboxes: []}}`. Every row requires the exact native `scope`.

  * Services: `application_name`, `environment`. One trusted mapping per scope;
    environment is not inferred from the tenant, workspace or instance name.
  * Workflows: `registry_id`, `name`, `definition_version`, `policy_version`,
    `definition_digest` (the native `Loom.Workflow.digest/1`
    SHA-256), `operations` (name/version maps), `policy_refs` (opaque strings),
    `run_ids`; optional `input_schema`, `observed_at_unix_ms`, `description`
    (up to 2048 bytes), `step_count` and `gate_count` (0–256).
    Linked run projections include their creation time for labeled sample activity.
    Linked runs must be readable and match the exact digest. A host-supplied list
    is a bounded sample, not complete run discovery. Metadata is host reported.
  * Sandboxes: `sandbox_id`, `provider`, exact `workflow_id`, `step_id`, `attempt_id`,
    `state` (`:pending`, `:running`, `:stopped`, `:failed`, `:unknown`), `cleanup`
    (`:not_requested`, `:requested`, `:confirmed`, `:unknown`); optional
    `observed_at_unix_ms`, `created_at_unix_ms`, `display_name` (256 bytes), `region`,
    `cpu_millicores` and `memory_bytes` (nonnegative integers up to 2^53−1).
    CPU is measured consumption in thousandths of a core, not utilization of a limit.
    Stale, missing or future observations omit current CPU and memory measurements.
    The native attempt must be readable. State and cleanup remain separate;
    missing/stale/future observations produce unknown current values.

  The collection requires `:observe_resources`; rows require `:observe_service`,
  `:observe_workflow_definition` or `:observe_sandbox`. Native scope isolation and
  run/attempt read policies still apply. Collection and row authority is rechecked
  after callbacks/link verification. No endpoints, secrets or opaque handles.

  Reports are limited to 64 KiB, 64 rows per kind and 32 combined run references
  and sandbox rows. Extra fields and duplicate identities invalidate the report.
  Callbacks use the executor inventory's 250 ms deadline and heap bound; serve
  cached observations rather than probing resources during a dashboard request.
  """
  @callback snapshot(context :: map(), options :: map()) :: {:ok, map()} | {:error, term()}
end
