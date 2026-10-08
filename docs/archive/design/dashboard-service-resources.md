# UX-09 — Service resources

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

Workflows is a read-only host registry. Execution is the canonical service page
for Workers, Sandboxes and Capacity. Schedules retains its independent occurrence
model. Graph/timeline investigation and the lower inspector/history split remain
unchanged.

## Identity and contracts

`service_resources: %{module: MyHost.Catalog, options: %{}, stale_after_ms: 30_000}`
is an optional immutable instance configuration. `Loom.ServiceResources` documents
the callback; `Loom.resources/2` / `loom_query:resources/3` reads it. No database
migration, backfill, resource provisioning or workflow deployment is introduced.

The host supplies a timestamped report with three bounded collections:

- `services`: explicit application display name and environment for an exact
  application/tenant/resource scope. Environment is never inferred from workspace,
  tenant or instance labels. Identity mappings use the report's freshness.
- `workflows`: registry ID, definition version, content digest, policy version,
  referenced operations/policies, optional input schema, observation timestamp,
  and a bounded sample of linked run IDs. Use `Loom.Workflow.digest/1` on the exact
  definition. A run link is exposed only when the native run is currently readable
  in the same scope and its full definition digest matches. Matching names or
  version labels alone are insufficient. The metadata and schema are host reports,
  not a native authoring/deployment system or a guarantee of worker eligibility.
- `sandboxes`: external provider/resource identity mapped to one exact native
  workflow/step/attempt, with separately reported lifecycle and cleanup state.
  Only readable native attempts can be linked. A provider may supply an Airlock
  mapping; Loom does not probe Airlock or infer a sandbox from an operation name.

The query enforces exact instance and native scope boundaries. `observe_resources`
allows collection access; `observe_service`, `observe_workflow_definition` and
`observe_sandbox` govern rows. Run and attempt read policies still apply. Private
provider options and foreign rows never enter the response. Collection authority
is checked before and after provider/target resolution; definition and sandbox
row authority is rechecked after target reads. Policies run outside transactions.
Visibility is independent of run collection permission, capacity administration
and telemetry permission.

Reports are bounded to 64 KiB, 64 rows per collection and 32 combined linked-run
references plus sandbox mappings. Duplicate identities, extra fields, malformed
values and oversized reports invalidate the whole snapshot. The existing guarded
executor callback runner bounds provider work to 250 ms with a heap limit and
terminates it if its caller exits. Providers should return cached observations;
production probing and transport retries belong to the host. Target verification
runs through the normal bounded native read contracts, outside that callback.

## Freshness and meaning

Resource freshness uses both collection and row timestamps. Missing, expired or
future-dated observations cannot establish current sandbox state or cleanup;
current values become unknown while the last report and its time remain visible.
A fresh `stopped` report and `cleanup: requested` remain separate facts. No sandbox
cancel/delete UI is added and no request is described as completed cleanup.

The existing executor contract additionally accepts connectivity, eligible
operation/version pairs and capability labels. Stale reports clear all current
placement/capability values as well as health and capacity. Connectivity is not
placement eligibility; a host capability label is not proof of isolation, filesystem
policy or network enforcement. Missing operation eligibility is unknown; an
explicit empty list means no reported operations.

An absent provider, denial, invalid report, provider failure and an authorized
empty report have distinct presentations. The example host registers explicit
Product brief and Release notes templates and reports synthetic worker examples.
It has no Airlock sandbox observations by default. The disposable browser harness
alone supplies clearly named synthetic sandbox reports linked to real fixture
attempts; the persistent user preview is never seeded with those reports.

## Navigation and controls

- `/workflows` shows reported versions, policy/operation references, input schema
  and verified links. Native disclosures preserve their open state during refresh.
- `/execution?resource_tab=workers|sandboxes|capacity` owns resource tabs. Worker and
  sandbox observations ignore run cohort filters. Capacity retains the selected
  cohort's range/search/status separately from instance-wide admission controls.
- Runs' Execution link opens the canonical Capacity tab with the current workspace
  and cohort. Legacy `?view=execution` and capacity/outstanding receipt bookmarks
  redirect there. There are no duplicate capacity forms on Runs.
- Capacity and outstanding commands retain their existing preview, authority,
  expected revision, idempotency and receipt behavior. Tabs and the cohort-filter
  return link preserve pending reviewed state; scope changes clear it. Budget
  remains in Runs → Usage, with independent state and receipts.
- Opening a bookmark or changing a presentation tab never submits a command.
  Worker admission pause does not cancel running work; outstanding limits do not
  establish external free slots or resource cleanup.

## Qualification

See the UX-09 entry in [validation history](../validation.md) for the measured
checks. Repeat browser checks only against disposable PostgreSQL fixtures. The
resource browser script covers desktop/mobile, keyboard disclosures, registry and
sandbox target links, scope changes, stale/unknown evidence, reconnect and legacy
receipt navigation. Existing capacity/budget/attention and broad run/timeline
journeys continue to exercise their original assertions on the owning routes.
