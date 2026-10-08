# Getting started with Loom

This repository contains the complete local stack. It needs Docker Engine with
Compose v2+, Python 3 and OpenSSL on the host. Elixir, Erlang and dependencies are
built inside the images; no sibling checkout or model account is required.

Clone the repository, then start the local stack:

```sh
git clone https://github.com/absmach/loom.git
cd loom
python3 scripts/compose.py up
```

Open **http://localhost:4116/loom** and click **Start a sample run**. A separate
worker executes draft and review. Open the waiting approval, approve it and confirm
the action to complete the run. Both the dashboard and the authenticated API at
**http://localhost:4117** observe the same durable coordinator.

The helper initializes local credentials once, builds two release images, runs an
explicit migration job, and waits for PostgreSQL, Loom and the worker to be healthy.
The sample is deterministic and makes no model calls. The dashboard uses the
existing demo session: this profile is for local use and publishes ports only on
loopback. It is not a public multi-user authentication setup.

## Services and state

| Service | Responsibility | Retained state |
| --- | --- | --- |
| `postgres` | TLS database, separate migration/runtime roles | `loom-local_postgres` Docker volume |
| `loom` | API and dashboard sharing one coordinator | PostgreSQL workflows, events and receipts |
| `worker` | Independent client-only sample operations | `.local/compose/worker` journal and effect receipts |
| `migrate` | Explicit one-shot schema preparation | No continuously running migration process |

Credentials, the dashboard receipt authority, session key and local TLS certificate
are stored under `.local/compose`, which is ignored by Git and excluded from image
builds. Keep this directory together with the database volume; regenerating its
credentials is not a recovery procedure. The runtime container never receives the
database migration password. PostgreSQL has no published host port.

The local TLS certificate lasts one year. Renew it before expiry, retaining the
other credentials, then recreate the containers to reload it. Application and worker
tokens are distinct, mounted only where needed and read again on each API request.
Recreate the containers after replacing mounted credential files.

Choose unused ports before the first startup if needed:

```sh
LOOM_DASHBOARD_PORT=4216 LOOM_API_PORT=4217 python3 scripts/compose.py up
```

The chosen ports and current user's UID/GID are retained in
`.local/compose/compose.env`. Edit that file while the stack is stopped to change
ports later. This profile runs one worker; do not scale workers onto its shared
journal directory.

### Application and environment labels

The Workflows page shows the application's display name and deployment environment
separately from the selected workspace. Configure these in
`.local/compose/compose.env`:

```dotenv
LOOM_APPLICATION_NAME=My application
LOOM_ENVIRONMENT=Development
```

Recreate the dashboard host to apply them:

```sh
docker compose --env-file .local/compose/compose.env up -d --no-deps --wait loom
```

The local demo defaults are `Dashboard demo` and `Demo`. These are display metadata;
changing them does not rename workspace records, application scope IDs or stored
workflows. Rename a workspace through Settings → General. Environment is supplied
explicitly, never inferred from a workspace or application name.

## Stop, reopen and inspect

```sh
python3 scripts/compose.py status
python3 scripts/compose.py logs
python3 scripts/compose.py down
python3 scripts/compose.py up
```

`down` removes this project's containers and network and retains all data. Startup
does not submit or seed workflows. Interrupted effects remain subject to Loom's
existing recovery rules; completed workflows and approvals remain available.

You can use Compose directly after initialization. On a fresh checkout, run
`python3 scripts/compose.py init` first:

```sh
docker compose --env-file .local/compose/compose.env build loom worker
docker compose --env-file .local/compose/compose.env run --rm migrate
docker compose --env-file .local/compose/compose.env up -d --wait loom worker
docker compose --env-file .local/compose/compose.env down
```

Timezone scheduling requires schema **15**. Stop every old coordinator before
migration; old binaries reject this schema. Existing schedules keep their UTC
behavior, and new timezone schedules retain their reviewed timezone rules.
See [timezone scheduling](scheduling.md) for the calendar and upgrade contract.

Migrations are separate from runtime startup. For an upgrade, stop the stack, back
up the database and retained local state, build the new images, run `migrate`, then
start the stack. Do not use `down --volumes` unless deliberately deleting its data.
If startup fails, inspect `logs`; restore missing credentials instead of replacing
them. On coordinator/storage ownership loss the host exits; restart it deliberately
after addressing the cause. No automatic failover is configured.

The local verification observed this fail-stop behavior after database statement
timeouts during concurrent regression work. A deliberate restart retained the
completed and approved samples. To restart existing images after resolving a
database/host problem:

```sh
docker compose --env-file .local/compose/compose.env up -d --no-build --wait loom worker
```

## Verify the complete path

```sh
python3 scripts/check_compose.py --restart
```

This submits an automatically completing two-step sample through the public API,
checks application/worker credential separation, waits for the independent worker,
and opens the run in the dashboard. It stops the API and checks that worker health
detects the outage, then recreates only this Compose project's
containers, then verifies the original workflow, attempts, events, command replay
and worker receipts. It leaves the stack running and writes
`.local/compose/smoke-report.json`. Omit `--restart` to check without interrupting
the local stack. The interactive sample retains its human approval step.

For the optional browser regression (Node and the dashboard's Playwright development
dependencies required), run `node scripts/check_compose_browser.cjs`. It starts the
interactive sample, approves it through the UI and checks completion after reload.
`CHROMIUM_PATH` can select an installed Chromium binary.

Credential initialization can be checked without Docker with
`python3 scripts/test_compose.py`. It verifies repeated initialization, preservation
of retained secrets, and TLS certificate hostname validation.

## Authoring development workflows

The Compose host and independent worker include the six deterministic `authoring.*`
operations. Initialize the stack, then export definitions with
`python3 scripts/loom_dev.py register WORKFLOW.json .local/compose/authoring`.
The directory is mounted read-only and loaded at host startup. Restart the host to
load a new version; rebuild the worker when changing reviewed operation code.
No runtime executable upload is exposed. See [Authoring](authoring.md) for the full
scaffold, fixture, registration and API journey.

## Next steps

- [Use the dashboard](dashboard.md) to inspect runs, approve work and manage settings.
- [Author a workflow](authoring.md) using the CLI or MCP interface.
- [Embed Loom](embedding.md) in your own application.
- [Develop the dashboard locally](internal/development.md#native-dashboard-preview) with Mix instead of container rebuilds.
- [Operate a deployed host](operations.md) with explicit backup and recovery procedures.
