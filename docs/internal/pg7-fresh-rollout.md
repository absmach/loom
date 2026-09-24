# PG-7 fresh PostgreSQL preview rollout

Status: preparation started on 2026-09-24 after the user asked to move on because
PG-6 was taking too long. PG-6 workload qualification remains open; its three
one-hour soaks and larger retained-history capacity claims are deferred, not passed.
The functional and operating runners have now passed together on source
`9bd790a4d015095f47334e9991359fcc041cdc67d27e4c83caa3deb59afe0a8a`. Do not start further
large load runs as a prerequisite for this selected development preview.

## Selected target and scope

The current preview is `http://localhost:4115/loom`, identified by
`/tmp/loom-dashboard-current-preview.json`. The inspected process is PID 101027;
recheck that identity immediately before replacement. Its directory is
`/tmp/loom-dashboard-preview-vxtyanje`. The current store is Mnesia. Leave that
old test data intact; the user explicitly waived importing it.

Provision a fresh PostgreSQL 18.6 database using the pinned image already tested
by PG-6. Keep database files on persistent SSD storage, separate runtime/migration
roles and loopback-only networking. Do not reuse any unrelated local database.
Create the core schema at version 9 and the dashboard host tables administratively,
then run the host with only runtime credentials. Missing credentials, schema or
database availability must fail startup; there is no fallback to Mnesia.

The dashboard currently defaults to Mnesia, unlike the embedded example's normal
PostgreSQL default. Switch the dashboard's normal runtime default to PostgreSQL
while keeping explicitly selected legacy test paths until PG-8. Disable automatic
demo seeding for the new preview. The rollout smoke test deliberately creates one
local deterministic workflow, including its model report and approval receipt.

## Concrete implementation work

- Add a persistent preview launcher/configuration with generated private credential
  files, owned database identity, redacted status output and explicit start/stop.
  Test fixtures under `examples/postgres` use tmpfs and must not serve as the live
  preview's durable database configuration.
- Add an explicit durable signing-key file for the dashboard's approval receipts.
  The current application generates a new random key at every fresh-database boot;
  PG-6 fixtures override it, while PG-7 must retain the actual preview's authority
  across restarts. Missing or malformed configured key material must fail startup.
- Add the administrative fresh-schema command and a bounded SDK smoke verifier.
  Do not rely on qualification-only environment guards in `scripts/database.exs`
  for the normal preview's setup.
- Validate the prepared host on a separate loopback port before replacing 4115.
  Verify the PostgreSQL backend, stopped Mnesia, completed workflow, report,
  effect/approval receipt and exact replay after a controlled host restart.
- Replace the selected preview, check the browser and publish its non-secret
  manifest. Preserve the original process/log/store identification in rollout
  evidence. After the new host accepts work, recover forward on PostgreSQL rather
  than silently switching back to stale Mnesia state.

## Exit evidence

Record the source fingerprint, image, database/media identity without secrets,
backend/schema assertions, smoke workflow/report identity, restart/replay checks,
browser URL, resulting process/launch command and final non-secret manifest.
PG-7 closes when the selected running preview meets these checks. PG-8 separately
removes Mnesia modules/dependencies and performs the final post-removal release
checks. PG-7 does not claim that the deferred PG-6 large-history tiers passed.
