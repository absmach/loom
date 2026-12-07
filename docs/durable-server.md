# Run Loom for your workflows

The durable server runs a folder of workflow files on PostgreSQL. You write
workflows as JSON and workers in Python, JavaScript or Go; there is no Elixir to
write. Runs survive crashes and restarts of the server, the workers and the database.

It serves the same folder as the [local development server](getting-started.md#local-development-server),
so what you built there runs here unchanged. To get the dashboard as well, mount the
folder into the [Compose stack](#with-the-dashboard).

## The folder

```text
workflows/
  research.json        one file per workflow version
  research-2.json
  operations.json      optional: what differs from the defaults
```

Each workflow file is a [workflow definition](authoring.md), served under its `name`
and `definition_version`. Every operation a definition names is offered to your
workers, which record each model or tool call they make with `step`.

Leave room in a definition's `limits` for recovery: `max_steps` counts every attempt
in the run, so each lost worker uses one, and `max_attempts` is the most one step gets.
A two-step workflow with `max_steps: 2` fails the first time a worker dies.

`operations.json` sets the rest. A key with an `@` is an operation, `name@version`:

```json
{
  "agent.research@1": {
    "effect": "billable",
    "lease_ms": 120000,
    "recovery": {"billable": "suspend"}
  },
  "rate_limits": {"model-tokens": {"limit": 100000, "period_ms": 60000}},
  "circuit_breakers": {"model": {"failure_threshold": 5, "open_ms": 30000}},
  "lease_ms": 30000,
  "restart_recovery": "automatic"
}
```

| Per operation | Meaning |
| --- | --- |
| `effect` | `read_only`, `billable`, `idempotent_mutation` (default) or `uncertain_mutation`; see [effects](concepts.md#effects-and-uncertainty) |
| `lease_ms` | How long a worker that went silent keeps the step before another worker gets it, 3,000 to 600,000. Set it above the longest time your worker cannot send a heartbeat |
| `recovery` | What happens to a call the lost worker had begun and not recorded: `billable` is `retry` (default) or `suspend`; `uncertain` is `reconcile` (default) or `suspend`; `on_unresolved` is `surface` (default), `fail` or `suspend` |
| `automatic_retry` | `true` lets a step's `retry` policy repeat a failed `billable` operation |
| `journaled` | `false` for an operation that does not record its calls with `step`. If its worker is lost, the run stops for a person |
| `http` | A destination the server calls itself, with no worker: `base_url`, `allow`, `headers`, `idempotency_header`, `timeout_ms` and others |

| For the whole server | Meaning |
| --- | --- |
| `rate_limits` | [Shared rate limits](execution-primitives.md#shared-rate-limits) by name: `limit`, `period_ms`, and optionally `partition` and `max_keys` |
| `circuit_breakers` | [Circuit breakers](execution-primitives.md#circuit-breakers) by name, all fields optional |
| `lease_ms` | The lease of operations that set none, default 30,000 |
| `max_outstanding` | Steps offered to or held by workers at once, 1 to 1,024, default 64 |
| `restart_recovery` | After the server restarts: `automatic` (default) resumes every run that can resume safely; `explicit` suspends all active runs for a person |

The server reads the folder when it starts. A mistake stops it with a message that
names the file and the setting.

## Start it

You need a PostgreSQL database with two roles: an administrative one that owns the
schema, and a runtime one for the server that cannot create anything.
[init.sh](../examples/postgres/init.sh) shows the SQL for the runtime role.

Build the image once from a checkout of Loom:

```sh
docker build -f docker/Dockerfile --target server -t loom-server .
```

Create the tokens. Applications start and read runs with one, workers take steps with
the other, and neither can do the other's job:

```sh
mkdir -p secrets
openssl rand -hex 32 > secrets/app.token
openssl rand -hex 32 > secrets/worker.token
```

Put the database settings in `loom.env`, and the two database passwords in
`secrets/runtime.password` and `secrets/admin.password`. The container runs as user
1000, which must be able to read these files:

```dotenv
LOOM_PG_HOST=db.example.com
LOOM_PG_DATABASE=loom
LOOM_PG_USERNAME=loom_runtime
LOOM_PG_PASSWORD_FILE=/secrets/runtime.password
LOOM_APP_TOKEN_FILE=/secrets/app.token
LOOM_WORKER_TOKEN_FILE=/secrets/worker.token
```

Prepare the database, then start the server:

```sh
docker run --rm --env-file loom.env -v "$PWD/secrets:/secrets:ro" \
  -e LOOM_PG_ADMIN_USERNAME=loom_migrator -e LOOM_PG_ADMIN_PASSWORD_FILE=/secrets/admin.password \
  loom-server bin/migrate

docker run -d --name loom --restart unless-stopped --env-file loom.env \
  -v "$PWD/secrets:/secrets:ro" -v "$PWD/workflows:/workflows:ro" \
  -p 127.0.0.1:4117:4117 loom-server
```

The second command mounts all of `secrets`; in production, give the server only the
files it uses, not the administrative password.

`GET /health/ready` answers 200 once it accepts work. Point the SDKs at it:

```python
from loom_worker import Client

app = Client("http://127.0.0.1:4117", open("secrets/app.token").read().strip())
run = app.submit("first-run", "research", "1", {"topic": "otters"})
print(app.wait_for(run))
```

With Elixir installed you can skip Docker: set the same variables (and
`LOOM_WORKFLOWS`) and run `mix loom.serve --migrate`, then `mix loom.serve --durable`,
in `packages/loom_server`.

### Settings

| Variable | Meaning |
| --- | --- |
| `LOOM_WORKFLOWS` | The folder; `/workflows` in the image |
| `LOOM_APP_TOKEN_FILE`, `LOOM_WORKER_TOKEN_FILE` | The two token files |
| `LOOM_OPERATOR_TOKEN_FILE` | Optional third token: an application token that may also change limits, pause workflows, recover bad worker builds and correct accounting |
| `LOOM_PG_HOST`, `LOOM_PG_DATABASE`, `LOOM_PG_USERNAME` | The database and the runtime role |
| `LOOM_PG_PASSWORD_FILE` or `LOOM_PG_PASSWORD` | The runtime role's password |
| `LOOM_PG_PORT`, `LOOM_PG_POOL_SIZE` | Default 5432 and 8 |
| `LOOM_PG_TLS` | `verify` (default) checks the database's certificate; `local` allows no TLS, only for a database at 127.0.0.1 or ::1 |
| `LOOM_PG_CA_FILE` | The CA certificate, when it is not a public one |
| `LOOM_HTTP_IP`, `LOOM_HTTP_PORT` | Listen address: 127.0.0.1 and 4117; 0.0.0.0 in the image |
| `LOOM_INSTANCE_ID` | Names this server's runs in the database, default `loom`. Another ID starts empty |
| `LOOM_PG_ADMIN_USERNAME`, `LOOM_PG_ADMIN_PASSWORD_FILE` | Only for the migration |

The server speaks plain HTTP. Put a TLS proxy in front of it before tokens cross a
network.

## When something fails

| What happens | What Loom does |
| --- | --- |
| A worker dies during a call | After the operation's `lease_ms`, another worker gets the step. Recorded calls are not made again; the interrupted one is, unless `effect` and `recovery` say otherwise |
| The server dies | Start it again (`--restart unless-stopped` does). Runs continue. Workers keep trying to reach it for as long as their lease lasts, so a call they finished meanwhile is recorded, not repeated. Set `lease_ms` longer than a restart takes |
| The database restarts | The server stops with an error status, so that Docker, systemd or Kubernetes starts it again, and then continues as above |
| A provider says "try again in 30 seconds" | That call waits at least that long, also across a restart; see [per-call retries](execution-primitives.md#per-call-retries) |

Run one server per instance ID. A second one refuses to start while the first holds
the database; for automatic failover see [high availability](high-availability.md).

## Change things

- **Tokens:** the files are read on every request. Put the new token on a second line,
  move the clients over, then remove the old line. No restart is needed. Docker keeps
  serving the old content of a single mounted file that was *replaced*, so mount the
  directory, as above.
- **Workflows:** add a file with a new `definition_version` and restart the server.
  Runs finish on the version they started with, so keep the old file until they have.
- **Loom itself:** stop the server, back up the database, run `bin/migrate` from the
  new image, then start the new server. Upgrade workers after the server.

## With the dashboard

The [Compose stack](getting-started.md) includes PostgreSQL and the dashboard. Give it
your folder:

```sh
python3 scripts/compose.py up --workflows ~/my-app/workflows
```

At **http://localhost:4116/loom** the workflow list shows your workflows in place of the
built-in samples, and **Runs** shows every run.
Applications use the API at **http://localhost:4117** with the token in
`.local/compose/app.token`, and workers use the one in `.local/compose/worker.token`.
The folder is remembered. After changing it, run the command again, or restart with
`docker compose --env-file .local/compose/compose.env restart loom`.
Secrets that `operations.json` reads with `{"env": "NAME"}` go into
`.local/compose/operations.env` as `NAME=value` lines.

The stack's dashboard signs everyone in as a demo user, so it listens on this machine
only. To put the dashboard in front of other people, [embed it](../packages/loom_dashboard/README.md)
in an application with real sign-in.

## How this is checked

`python3 scripts/check_durable_server.py --output DIR` builds the release, starts its
own PostgreSQL container, and kills the server, the workers and the database while
runs are in the middle of a call. Every run has to complete, and no call may run again
after its result was recorded.
