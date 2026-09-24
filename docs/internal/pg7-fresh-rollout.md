# PG-7 fresh PostgreSQL preview rollout

Status: steps 1–2 (persistent database setup and runtime configuration) completed
on 2026-09-24. Steps 3–4 (preview verification and cutover) remain. The user selected
sequential delivery after asking to move on because PG-6 was taking too long. PG-6 workload qualification remains open; its three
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

## Step 1 checkpoint — persistent database ready

Implemented `scripts/preview_postgres.py` with explicit `init`, `start`, `prepare`,
`status`, and `stop` commands. Initialization creates owner-only credential files
and a non-secret manifest; repeat initialization refuses to replace credentials.
The launcher validates its container label, image, bind mount and loopback port
before operating on it. Stop/start preserves data and container identity. Docker's
`unless-stopped` policy also handles daemon restarts. No destructive reset command
is provided. State lives outside build output and is ignored by Git.

`examples/dashboard_host/scripts/prepare_preview_database.exs` runs only as an
administrative command with the host stopped. It applies core schema 9, grants the
restricted runtime role, applies the host SQL transactionally with checksum tracking,
and verifies runtime access. Repeated preparation succeeds without replacing data.
No qualification-only environment guard is required, and no dashboard is started.

Prepared target:

- State: `examples/dashboard_host/data/postgres-preview`.
- Container: `loom-preview-6cf39e2a8b808c90`.
- Database: `loom_preview`, at `127.0.0.1:37113`.
- Storage: ext4 on `/dev/nvme0n1p2`; the parent NVMe device reports non-rotating media.
- Core schema 9 and host schema 1; migration role `loom_migrator`, runtime role
  `loom_runtime`. Credentials are in private files, not this document or Git.
- Image remains the pinned PostgreSQL 18.6 digest above/in the launcher.
- Database is running; the selected dashboard preview has not been replaced.

Validation on source fingerprint
`adc34df3f419cfdef5289e0f73590049baf763d999afc52b4d82018a60cdd6b0`:
`python3 scripts/check_preview_postgres.py` passed all seven lifecycle/permission
checks and cleanup in a separate owned persistent database. It verified durable
settings, runtime writes, DDL/migration-write rejection, restart persistence,
repeatable initialization/setup behavior, credential protection and refusal to
stop a mismatched container. Evidence: `/tmp/loom-pg7-step1-check.log`. Python
compilation, Elixir formatting and whitespace checks also passed. An earlier test
run passed the assertions but found a fixture cleanup permission issue; the fixed
cleanup and complete check then passed together.

Next: step 2 configures PostgreSQL as the dashboard default, uses only runtime
credentials in the host, adds the persistent approval signing key, and disables
automatic preview seeding. Step 3 verifies on a temporary port; step 4 switches
4115. PG-6 workload qualification remains deferred.

## Step 2 checkpoint — runtime configuration ready

The dashboard now defaults to PostgreSQL in both base and runtime configuration.
Mnesia is selected only by explicit legacy fixture configuration. Automatic demo
seeding defaults to false; browser/package fixtures that need seeded runs opt in
with `LOOM_DEMO_SEED=true`. Legacy test runners explicitly select their backend.

`DashboardHost.Secrets` reads owner-only regular files at application startup,
keeping secret contents out of release configuration. `LOOM_PG_PASSWORD_FILE` takes
precedence over the existing password environment variable with no fallback on
file errors. Fresh PostgreSQL hosts require `LOOM_RECEIPT_KEY_FILE`, containing
32 bytes encoded as 64 hex characters. Missing/malformed/permissive files block
startup. Imported stores still recover their recorded key; if a file is configured,
it must match. Explicit legacy Mnesia fixtures retain ephemeral authority until PG-8.

`scripts/preview_host.py configure` creates a private approval key and a non-secret
runtime manifest binding its fingerprint to the owned database identity. Repeating
setup preserves authority; subsequent key loss/replacement blocks startup rather
than generating a replacement. `run --port 4116` supplies runtime-only credential
file paths, clears inherited database/migration settings, disables seeding, and
runs the host in the foreground. It performs no schema changes or database startup.

The actual step 1 state directory now has its persistent key and runtime manifest;
configuration succeeded twice without replacing the key. No new host is running,
and the selected 4115 preview has not been replaced.

Validation:

- `scripts/check_preview_runtime.py`: seven checks passed with cleanup in an
  isolated persistent database (`/tmp/loom-pg7-step2-runtime.log`). Two fresh host
  VMs used the default PostgreSQL backend and runtime role, left Mnesia stopped,
  created zero workflows, and produced identical signed receipts. Missing keys,
  credentials, core/host schemas and database availability failed startup without
  implicit migrations. Lost/changed authority was rejected by the launcher.
- `scripts/check_preview_postgres.py`: all seven existing database lifecycle checks
  and cleanup passed (`/tmp/loom-pg7-step2-database.log`).
- Explicit legacy host suite: 135 passed, 5 normally excluded
  (`/tmp/loom-pg7-step2-host-tests.log`).
- Compilation with warnings as errors, Elixir formatting, Python compilation,
  architecture boundaries and whitespace checks passed.

The broader PG-6 matrix was not rerun for this checkpoint. Step 3 now verifies the
prepared preview on a separate loopback port with a complete workflow, report,
effect/approval receipt, restart/replay and browser checks. Step 4 replaces 4115.
