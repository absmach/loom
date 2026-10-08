# PG-7 fresh PostgreSQL preview rollout

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../README.md) and
> [current status and roadmap](../internal/roadmap.md). Original evidence and limits remain below.

Status: **PG-7 complete**. All four steps, including the selected preview cutover,
completed on 2026-09-24. PostgreSQL serves `http://localhost:4115/loom`. The user selected
sequential delivery after asking to move on because PG-6 was taking too long. PG-6 workload qualification remains open; its three
one-hour soaks and larger retained-history capacity claims are deferred, not passed.
The functional and operating runners have now passed together on source
`9bd790a4d015095f47334e9991359fcc041cdc67d27e4c83caa3deb59afe0a8a`. Do not start further
large load runs as a prerequisite for this selected development preview.

## Selected target and scope

The selected preview is `http://localhost:4115/loom`, identified by
`/tmp/loom-dashboard-current-preview.json`. It now uses PostgreSQL, PID 2843380,
with launch evidence and logs in `/tmp/loom-pg7-step4-mw67n8uo`. The original Mnesia
process (PID 101027) was stopped gracefully. Its logs and all 18 store files remain
in `/tmp/loom-dashboard-preview-vxtyanje`; the user explicitly waived importing
that test data. Recheck the manifest and process identity before future operations.

Provision a fresh PostgreSQL 18.6 database using the pinned image already tested
by PG-6. Keep database files on persistent SSD storage, separate runtime/migration
roles and loopback-only networking. Do not reuse any unrelated local database.
Create the core schema at version 9 and the dashboard host tables administratively,
then run the host with only runtime credentials. Missing credentials, schema or
database availability must fail startup; there is no fallback to Mnesia.

The dashboard originally defaulted to Mnesia, unlike the embedded example's normal
PostgreSQL default. Step 2 switched the dashboard's normal runtime default to PostgreSQL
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


## Step 3 checkpoint — prepared preview verified

`scripts/check_preview_rollout.py` verified the actual owned persistent database
on loopback port 4116 using the same runtime environment as `preview_host.py`.
It starts two separate host VMs, stops each gracefully, and retains one deterministic
workflow. It neither prepares schemas nor replaces the selected preview. The host
receives only runtime credentials; the runner separately reads the administrative
host-schema ledger to verify version 1 and its SQL checksum.

The SDK verifier `examples/dashboard_host/scripts/verify_preview.exs` checks the
PostgreSQL store, core schema 9, restricted runtime role and stopped Mnesia. The
smoke workflow completes a transactional host draft mutation, review and signed
approval. Its draft attempt retains one model attribution report and a synthetic
20-token measurement; no model provider is called.

Validation passed on source fingerprint
`0e677d46c867cad3099d18edce3766d75d0224442cfe145561092679c9a5dc90`
(base revision `f737f7c`, with the step 3 changes):

- Evidence: `/tmp/loom-pg7-step3-5pxqejg5/report.json`, alongside host/browser logs,
  the private replay checkpoint, downloaded report and desktop/mobile screenshots.
- Workflow: `wf-0e2d30d66b7e3497b2c42f3aadfb539c29c0c8c05e15cf751b67c0fbe789ec62`,
  titled **PG-7 PostgreSQL smoke**. Draft attempt `execution-7`, report command
  `pg7-report` at revision 1, approval command `pg7-approve`.
- Submission, report and approval replay return their original results (the report
  API explicitly marks duplicates). Approval signing authority stays identical.
  Before and after restart/replay, SDK snapshots, attempt evidence, effect receipt,
  document and events are equal. All eight compared durable tables retain exactly
  the same row counts and hashes: one workflow, three tasks, two attempts, one
  effect and one host draft, with no duplicate execution or report revision.
- Browser checks pass before and after restart: one completed run, LiveView
  connection, model report/history, report download, reload, desktop/mobile layout,
  and no page or HTTP errors. Downloaded report bytes remain identical, SHA-256
  `05e949054b205e31a1c52bcc14575da134b91d23af39a6a7ad2a1355cf2de379`.
- The browser exposed an existing `/favicon.ico` 500: the host lacked both a favicon
  declaration and an HTML error renderer. The layout now declares an empty icon;
  `DashboardHost.ErrorHTML` renders missing routes as 404. The runner checks this
  response and Chromium network failures as well as JavaScript errors.
- Temporary host PIDs 2815852 and 2816282 both exited cleanly with code 0. Port 4116
  is stopped. The PostgreSQL database remains running with the completed smoke run.
- Explicit legacy host regression suite: **135 passed, 5 excluded**, recorded in
  `/tmp/loom-pg7-step3-host-tests.log`. Elixir formatting, Python/Node syntax,
  architecture boundaries and whitespace checks passed.

Initial verifier runs had workflow-ID/selector mistakes and a missing default
Playwright browser binary. The original partial workflow was retained and resumed
through the SDK; a completed approval was recovered from its immutable audit for
exact replay. No database reset, deletion, extra workflow or Mnesia import was
used to get a passing result. The final complete run used installed Chromium
151.0.7922.34 via `CHROMIUM_PATH` and passed on unchanged source. The earlier logs
remain under `/tmp/loom-pg7-step3-*` as failed/superseded development evidence.

The original selected preview manifest is unchanged: PID 101027 at
`http://localhost:4115/loom` still responds HTTP 200. **Next is step 4**: recheck its
identity, replace it with the verified PostgreSQL host, check the browser and
publish the final non-secret manifest. PG-7 is not closed until that cutover.
PG-6 deferred workload tiers and PG-8 Mnesia removal remain separate.


## Step 4 checkpoint — selected preview switched; PG-7 complete

Cutover passed on **2026-09-24 at 21:20:09 UTC**. The current preview is
**http://localhost:4115/loom**, backed by the same owned persistent PostgreSQL
container and database verified in step 3. No runtime source changes were needed:
revision `48a0c215271141ed31927c2d25ea4c09c12ff58a`, source fingerprint
`0e677d46c867cad3099d18edce3766d75d0224442cfe145561092679c9a5dc90`.

Before replacement, the cutover checked the original PID, process start identity,
command, working directory and loopback listener, then used a process-bound signal
handle for graceful SIGTERM. It preserved the original manifest, launch script,
log/store paths and post-shutdown inventory in
`/tmp/loom-pg7-step4-mw67n8uo/original-preview.json` and `report.json`. The original
Mnesia directory and its 18 files were left intact. The cutover created no new
workflow and imported no legacy state.

The new host is **PID 2843380**, listening only on `127.0.0.1:4115`. It uses
`preview_host.runtime_environment`, with the PostgreSQL default, runtime credential
file, persistent signing-key file and seeding disabled. Its one-time startup
command, run from `examples/dashboard_host`, was:

```sh
mix run --no-halt scripts/verify_preview.exs restart /tmp/loom-pg7-step4-mw67n8uo
```

The script verifies the saved step 3 checkpoint once; the normal dashboard
application then remains running under `--no-halt`. The process is detached from
the cutover command, with output in `/tmp/loom-pg7-step4-mw67n8uo/server.log`.
For a future ordinary foreground restart after stopping the identified current
host, use the existing launcher from the repository root:

```sh
python3 scripts/preview_host.py run --port 4115
```

Do not rerun the initial one-workflow verifier after adding other preview work.
This is a local development process, not a newly installed system service; the
host does not automatically restart at machine boot. The database retains its
existing persistent storage and Docker restart policy. After any manual host
restart, refresh the manifest with the actual new process identity and checks.

Final verification in the selected running host passed:

- PostgreSQL store, core schema 9, host schema 1/checksum, runtime role only,
  stopped Mnesia and disabled demo seeding.
- The original completed smoke workflow, report revision, effect receipt and
  signed approval; exact submission/report/approval replay and equality of all
  eight durable-table counts/hashes against step 3.
- Browser checks at `http://localhost:4115`: LiveView connection, one completed
  workflow, model report/history, execution-report download, reload, desktop and
  mobile layout, correct missing-route 404 and no browser/HTTP errors.
- The execution report remains byte-identical to step 3, SHA-256
  `05e949054b205e31a1c52bcc14575da134b91d23af39a6a7ad2a1355cf2de379`.
- Host log contains no error entry; the new PID still owns port 4115 after the
  cutover command exits. The old Mnesia process is stopped.

Evidence: `/tmp/loom-pg7-step4-mw67n8uo/report.json`, `restart.json`,
`restart-browser.json`, `restart-desktop.png`, `restart-mobile.png`, `browser.log`
and `server.log`. The final non-secret manifest was published atomically to
`/tmp/loom-dashboard-current-preview.json`, with a copy at
`/tmp/loom-pg7-step4-mw67n8uo/current-preview.json`. It records the process and
launch command, database/media identity, schema/backend, source, smoke identity,
report digest and evidence paths; it contains no passwords or signing key.

**PG-7 is closed. Next is PG-8**, removal of Mnesia code/dependencies and final
qualification on the resulting source. PG-6 long load/soak tiers remain deferred,
not passed. Recover forward on PostgreSQL if this preview fails; do not switch
back to the preserved but stale Mnesia store.
