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

It prints the address and a token to sign in with. Open **http://localhost:4117**, sign
in, and start the workflow `sample` from **Workflows**. A separate worker drafts and
reviews a text; then the run waits for you. Open the approval, approve it, and the run
completes. Applications, agents and workers use the same address, with their own tokens.

The helper creates local credentials once, builds two images, runs the migration as a
separate job, and waits until PostgreSQL, Loom and the worker are healthy. The sample
makes no model calls.

The stack serves the workflow files in `.local/compose/workflows`: add your own there and
the server offers them within seconds. To serve a folder of your own instead, start it with
`python3 scripts/compose.py up --workflows DIR`. [Run Loom for your workflows](durable-server.md)
explains the folder, users and tokens; the stack runs exactly that server.

## Services and state

| Service | Responsibility | Retained state |
| --- | --- | --- |
| `postgres` | TLS database, separate migration/runtime roles | `loom-local_postgres` Docker volume |
| `loom` | API, MCP endpoint and dashboard on one port | PostgreSQL: workflows, runs, events and receipts |
| `worker` | Independent client-only sample operations | `.local/compose/worker` journal and effect receipts |
| `migrate` | Explicit one-shot schema preparation | No continuously running migration process |

Credentials and the local TLS certificate are stored under `.local/compose`, which is
ignored by Git and excluded from image builds. Keep this directory together with the database volume; regenerating its
credentials is not a recovery procedure. The runtime container never receives the
database migration password. PostgreSQL has no published host port.

| File in `.local/compose` | Who uses it |
| --- | --- |
| `access/users` | People and agents, one `name role token` per line; the first is you, as operator. Changes apply at once |
| `app.token` | Applications: start, read and steer runs |
| `worker.token` | Workers |
| `operator.token` | Scripts that deploy workflows or change limits |
| `operations.env` | Secrets that `operations.json` reads with `{"env": "NAME"}`, as `NAME=value` lines |

The local TLS certificate lasts one year. Renew it before expiry, retaining the
other credentials, then recreate the containers to reload it, and also after
replacing one of the token files.

Choose another port before the first startup if 4117 is taken:

```sh
LOOM_API_PORT=4217 python3 scripts/compose.py up
```

The port and current user's UID/GID are retained in
`.local/compose/compose.env`. Edit that file while the stack is stopped to change
the port later. The port is published on this machine only; to let others in, put a TLS
proxy in front and see [the dashboard](durable-server.md#the-dashboard). This profile runs one worker; do not scale workers onto its shared
journal directory.

### Application and environment labels

The Workflows page shows the application's display name and deployment environment
separately from the selected workspace. Configure these in
`.local/compose/compose.env`:

```dotenv
LOOM_APPLICATION_NAME=My application
LOOM_ENVIRONMENT=Development
```

Recreate the server to apply them:

```sh
docker compose --env-file .local/compose/compose.env up -d --no-deps --wait loom
```

The local defaults are `Loom` and `Local`. These are display metadata;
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

The current runtime requires schema **21** (timezone scheduling arrived in schema 15).
Stop every old coordinator before migration; old binaries reject a newer schema. Existing schedules keep their UTC
behavior, and new timezone schedules retain their reviewed timezone rules.
See [timezone scheduling](scheduling.md) for the calendar and upgrade contract.

Migrations are separate from runtime startup. For an upgrade, stop the stack, back
up the database and retained local state, build the new images, run `migrate`, then
start the stack. Do not use `down --volumes` unless deliberately deleting its data.
If startup fails, inspect `logs`; restore missing credentials instead of replacing
them. On coordinator/storage ownership loss the host exits with an error and Docker
starts it again until it has the database back. No automatic failover is configured.

A stack created before v0.3.2 ran the dashboard's example host. Run
`python3 scripts/compose.py up` once: it adds the new files and copies the workflows you
registered. The dashboard is now on the API's port, with sign-in, and its run list starts
empty: the new server keeps its runs under another instance ID, and the old runs stay in
the database. To start existing images again without building:

```sh
docker compose --env-file .local/compose/compose.env up -d --no-build --wait loom worker
```

## Verify the complete path

```sh
python3 scripts/check_compose.py --restart
```

This submits an automatically completing two-step sample through the public API,
checks application/worker credential separation, waits for the independent worker,
signs in to the dashboard and opens the run there. It stops the API and checks that worker health
detects the outage, then recreates only this Compose project's
containers, then verifies the original workflow, attempts, events, command replay
and worker receipts. It leaves the stack running and writes
`.local/compose/smoke-report.json`. Omit `--restart` to check without interrupting
the local stack. The interactive sample retains its human approval step.

For the optional browser regression (Node and the dashboard's Playwright development
dependencies required), run `node scripts/check_compose_browser.cjs`. It signs in, starts
the interactive sample, approves it through the UI and checks completion after reload.
`CHROMIUM_PATH` can select an installed Chromium binary.

Credential initialization can be checked without Docker with
`python3 scripts/test_compose.py`. It verifies repeated initialization, preservation
of retained secrets, and TLS certificate hostname validation.

## Local development server

To build workers against Loom without Docker, PostgreSQL or credentials, run the
dev server from a directory of workflow definitions:

```sh
cd packages/loom_server
mix loom.serve --workflows ../../my-app/workflows --skip-time
# Loom dev server at http://127.0.0.1:7070
#   tokens: dev (application), dev-worker (workers)
```

- **Workflows:** every `*.json` in the directory is a workflow-v1 definition (the
  format `scripts/loom_dev.py validate` checks), served under its `name` and
  `definition_version`. Every operation the definitions name is registered for
  remote workers as a journaled operation; an optional `operations.json` sets
  effects, e.g. `{"agent.research@1": {"effect": "billable"}}` (default
  `idempotent_mutation`), rate limits, circuit breakers, leases and recovery; see
  [the folder](durable-server.md#the-folder).
- **Changes are served at once:** save a file and the server offers it a second or two
  later. Here a version may be edited in place; the durable server wants a new
  `definition_version` for changed content.
- **Workers and apps:** point the JavaScript, Python or Go worker at the URL with
  token `dev-worker`, and the application client with token `dev`.
- **Virtual time:** sleeps, wait timeouts, retry backoffs and deadlines follow a
  virtual clock. `client.advanceTime(ms)` / `client.skipTime()` (Python
  `advance_time` / `skip_time`; HTTP `POST /v1/dev/time/advance` with `{"ms"}` and
  `POST /v1/dev/time/skip`, with an optional `workflow_id` to skip only while that
  run waits on time alone; `GET /v1/dev/time`) move it. With `--skip-time` the
  clock jumps to the next timer by itself while every active run waits on a sleep
  or backoff alone, so a workflow that sleeps for days finishes in a moment. A run
  waiting for a signal, event or approval pauses skipping until you act.
- **Faults:** `POST /v1/dev/faults` makes the engine crash a worker at a journaled
  call, lose a result or lease, or cut workers off, to test failure handling; see
  [Testing failure handling](testing-failures.md).
- State is in memory and lost when the server stops; it listens on loopback only. To
  run the same folder for real, see [run Loom for your workflows](durable-server.md).
  Inside an Elixir test, `Loom.Clock` gives the same control.
- **Test kits:** `loom_worker.testing` (Python), `loom-sdk/testing` (JavaScript) and
  `loom_go/testkit` (Go) run a workflow against the dev server with the handlers
  under test, in the test process, with mocked calls and time skipped; see
  [testing workers](testing-failures.md#testing-workers-with-the-test-kit).

## Authoring development workflows

The stack and its worker include six deterministic `authoring.*` operations. Copy a checked
definition into the served folder with
`python3 scripts/loom_dev.py register WORKFLOW.json .local/compose/workflows`; the server
offers it within seconds. Rebuild the worker when you change operation code: workflows are
data, and no code is uploaded to the server. See [Authoring](authoring.md) for the full
scaffold, fixture, registration and API journey.

## Next steps

- [Use the dashboard](dashboard.md) to inspect runs, approve work and manage settings.
- [Author a workflow](authoring.md) using the CLI or MCP interface.
- [Embed Loom](embedding.md) in your own application.
- [Develop the dashboard locally](internal/development.md#native-dashboard-preview) with Mix instead of container rebuilds.
- [Operate a deployed host](operations.md) with explicit backup and recovery procedures.
