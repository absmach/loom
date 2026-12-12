# Run Loom for your workflows

The durable server runs a folder of workflow files on PostgreSQL. You write
workflows as JSON and workers in Python, JavaScript or Go; there is no Elixir to
write. Runs survive crashes and restarts of the server, the workers and the database.

It serves the same folder as the [local development server](getting-started.md#local-development-server),
so what you built there runs here unchanged. The API, the [MCP endpoint](#from-an-agent-or-a-script)
for agents and the [dashboard](#the-dashboard) share one port. To try it all with one command,
use the [Compose stack](#with-docker-compose).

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

Leave room in a definition's `limits` for recovery: `max_attempts` is how often one step
may start, so each lost worker uses one. With `max_attempts: 1`, a step does not survive
the loss of its worker.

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
| `description`, `input_schema`, `output_schema` | What the operation does and takes, for people and agents who write workflows. Validating a definition checks its steps against them. No run depends on them, so they may change |
| `http` | A destination the server calls itself, with no worker: `base_url`, `allow`, `headers`, `idempotency_header`, `timeout_ms` and others |

| For the whole server | Meaning |
| --- | --- |
| `rate_limits` | [Shared rate limits](execution-primitives.md#shared-rate-limits) by name: `limit`, `period_ms`, and optionally `partition` and `max_keys` |
| `circuit_breakers` | [Circuit breakers](execution-primitives.md#circuit-breakers) by name, all fields optional |
| `lease_ms` | The lease of operations that set none, default 30,000 |
| `max_outstanding` | Steps offered to or held by workers at once, 1 to 1,024, default 256. Further steps wait, those of higher priority and of older runs first |
| `restart_recovery` | After the server restarts: `automatic` (default) resumes every run that can resume safely; `explicit` suspends all active runs for a person |

The server follows the folder: see [deploy a change](#deploy-a-change). The settings for
the whole server are read at start only.

An `http` destination's secrets belong in the environment: write
`"headers": {"authorization": {"env": "NAME", "prefix": "Bearer "}}`. A header written
out in the file is stored in the database with the destination.

## Start it

You need a PostgreSQL database with two roles: an administrative one that owns the
schema, and a runtime one for the server that cannot create anything.
[init.sh](../examples/postgres/init.sh) creates the runtime role. Mounted in the
official `postgres` image's `/docker-entrypoint-initdb.d/`, it takes the role's password
from `LOOM_PG_RUNTIME_PASSWORD` or, for Docker and Kubernetes secrets, from the file
`LOOM_PG_RUNTIME_PASSWORD_FILE` names; the image itself reads `POSTGRES_PASSWORD_FILE`.
Both are read as the `postgres` user, so the files must be readable by it: Docker and
Kubernetes secrets are; a private bind-mounted file is not, and
[postgres-start.sh](../docker/postgres-start.sh) shows how Compose copies one first.

Pull a release's image, or build it from a checkout of Loom:

```sh
docker pull ghcr.io/absmach/loom-server:v0.4.0
docker tag ghcr.io/absmach/loom-server:v0.4.0 loom-server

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
| `LOOM_OPERATOR_TOKEN_FILE` | Optional third token: an application token that may also [deploy workflows](#from-an-agent-or-a-script), change limits, pause workflows, recover bad worker builds and correct accounting |
| `LOOM_USERS_FILE` | Optional: [people and agents by name](#the-dashboard), and with it the dashboard |
| `LOOM_PUBLIC_URL` | The address people open the dashboard at, behind a proxy |
| `LOOM_APPLICATION_NAME`, `LOOM_ENVIRONMENT` | Shown in the dashboard, default `Loom` and `default` |
| `LOOM_PG_HOST`, `LOOM_PG_DATABASE`, `LOOM_PG_USERNAME` | The database and the runtime role |
| `LOOM_PG_PASSWORD_FILE` or `LOOM_PG_PASSWORD` | The runtime role's password |
| `LOOM_PG_PORT`, `LOOM_PG_POOL_SIZE` | Default 5432 and 8 |
| `LOOM_PG_TLS` | `verify` (default) checks the database's certificate; `local` allows no TLS, only for a database at 127.0.0.1 or ::1; `off` allows no TLS to a database on a private network (see below) |
| `LOOM_PG_CA_FILE` | The CA certificate, when it is not a public one |
| `LOOM_HTTP_IP`, `LOOM_HTTP_PORT` | Listen address: 127.0.0.1 and 4117; 0.0.0.0 in the image |
| `LOOM_INSTANCE_ID` | Names this server's runs in the database, default `loom`. Another ID starts empty |
| `LOOM_ARCHIVE_DIR` | Optional: a directory for [archived runs](storage-lifecycle.md). Keep it as carefully as the database |
| `LOOM_RETENTION_DAYS` | Optional: delete finished runs older than this many days, in the background; with `LOOM_ARCHIVE_DIR`, each is archived first. See [rolling retention](storage-lifecycle.md#rolling-retention) |
| `LOOM_PG_ADMIN_USERNAME`, `LOOM_PG_ADMIN_PASSWORD_FILE` | Only for the migration |

The server speaks plain HTTP. Put a TLS proxy in front of it before tokens cross a
network.

**A database without TLS.** Inside one private network (a Compose or Kubernetes
network, a VPC) the database may not offer TLS. `LOOM_PG_TLS=off` allows that, but
only to a private address: loopback, 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16 or
IPv6 unique-local (fc00::/7). A name such as `postgres` is resolved whenever a
connection opens, and every address it gives must be private; otherwise the server
does not connect, and says so (`postgres_host_not_private`). The password and the
runs cross that network unencrypted, so every start logs a warning, and the
dashboard's storage page shows the connection as not encrypted.

## When something fails

| What happens | What Loom does |
| --- | --- |
| A worker dies during a call | After the operation's `lease_ms`, another worker gets the step. Recorded calls are not made again; the interrupted one is, unless `effect` and `recovery` say otherwise |
| The server dies | Start it again (`--restart unless-stopped` does). Runs continue. Workers keep trying to reach it for as long as their lease lasts, so a call they finished meanwhile is recorded, not repeated. Set `lease_ms` longer than a restart takes |
| The database restarts | The server stops with an error status, so that Docker, systemd or Kubernetes starts it again, and then continues as above |
| A provider says "try again in 30 seconds" | That call waits at least that long, also across a restart; see [per-call retries](execution-primitives.md#per-call-retries) |

A server keeps every run, up to 1,000,000; then it refuses new ones (`quota_exceeded`).
Set `LOOM_RETENTION_DAYS` to delete finished runs after that many days. Or set `LOOM_ARCHIVE_DIR` and [archive old runs](storage-lifecycle.md#archive-verify-then-prune)
to keep the database small; an operator can also set a lower limit. Archived runs still
count toward the million, until their identities are
[retired](service-operations.md#retire-identities-and-clean-archives). To page through many
runs, use `GET /v1/runs?totals=false`.

Run one server per instance ID. A second one refuses to start while the first holds
the database; for automatic failover see [high availability](high-availability.md).

## Change things

- **Tokens:** the files are read on every request. Put the new token on a second line,
  move the clients over, then remove the old line. No restart is needed. Docker keeps
  serving the old content of a single mounted file that was *replaced*, so mount the
  directory, as above.
- **Workflows:** [deploy a change](#deploy-a-change), without a restart.
- **Settings for the whole server** in `operations.json`: restart the server. Limits and
  circuit breakers can also be changed [over the API](../packages/loom_server/API.md#instance-administration).
- **Loom itself:** stop the server, back up the database, run `bin/migrate` from the
  new image, then start the new server. Upgrade workers after the server.

## Deploy a change

Add a file with a new `definition_version`. A second or two later the server offers that
version; nothing restarts.

- **A version never changes.** Runs, retries and people rely on what `research` version 1
  is, so changed content under the same name and version is refused. The development
  server does let you edit a version in place.
- **Runs finish on the version they started with**, also after you remove its file. Removing
  it stops new runs of that version. Its failed runs can still be retried. Schedules and event
  triggers keep the version they were created with, until you change them.
- **All or nothing.** If any file has a mistake, nothing changes. The log and
  `GET /v1/deployments` say what is wrong. A server that starts with such a folder
  serves what was deployed before; a new one, with nothing deployed, does not start.
- **An operation's `effect`, `recovery`, `automatic_retry` and `journaled` never change**
  either, because running steps depend on them: use a new operation version. Its
  `lease_ms`, its description and schemas, and an `http` destination may change.
- **An emptied folder changes nothing.** The server takes it for a missing mount. A new server
  may start with an empty folder.

### From an agent or a script

With the operator token, workflows can be deployed over the API, without access to the
folder:

```python
operator = Client("http://127.0.0.1:4117", open("secrets/operator.token").read().strip())
operator.deploy([definition], {"agent.write@1": {"effect": "billable"}}, dry_run=True)
operator.deploy([definition], {"agent.write@1": {"effect": "billable"}})
```

A refusal lists every problem at once. The same deployment can be sent again safely.
The JavaScript and Go clients have the same calls, and the
[API](../packages/loom_server/API.md#deployments) describes the request.

An agent connected to the server's [MCP endpoint](../packages/loom_server/README.md#workflows-as-mcp-tools)
with the operator token has tools for the same: it reads how a workflow is written and
which operations there are, checks its definition, deploys it and runs it.

What was deployed this way stays until it is retired (`operator.retire`); the folder
neither removes it nor is changed by it. New `http` destinations can only be set in
`operations.json`: an operator token must not be able to send the server's secrets to an
address of its choosing.

## The dashboard

Name the people who may use it in a file, and point `LOOM_USERS_FILE` at it:

```text
# name            role      token
ana@example.com   operator  4b1c...
release-agent     member    9f02...
auditor           viewer    77de...
```

| Role | May |
| --- | --- |
| `viewer` | Read everything |
| `member` | Also start, steer and cancel runs, decide approvals, and manage schedules and event triggers |
| `operator` | Also deploy workflows, pause them, change limits, recover bad worker builds, and archive runs |

The dashboard is then at the server's address, with the API. People sign in with their
token, which also works for the API and MCP, so an agent can be a user too. What they do is
recorded under their name. A token needs at least 32 characters: `openssl rand -hex 32`.
Without `LOOM_USERS_FILE`, the server has no dashboard.

The file is read on every use. A removed line ends that user's access and sessions at once;
a line with a mistake lets nobody in, and the log names it. Mount the directory the file is
in, not the file: Docker does not notice a replaced file.

Behind a proxy, set `LOOM_PUBLIC_URL` to the address people open, such as
`https://loom.example.com`. The dashboard then accepts live updates from that address only,
and sends its cookies over HTTPS only.

**Workers** shows every worker that asked for work in the last ten minutes. Workers that share a
name show as one, so give each its own.

## With Docker Compose

The [Compose stack](getting-started.md) runs this server with PostgreSQL, a user and a sample
worker. Give it your folder:

```sh
python3 scripts/compose.py up --workflows ~/my-app/workflows
```

The folder is remembered, and changes to it are deployed as above.

## How this is checked

`python3 scripts/check_durable_server.py --output DIR` builds the release, starts its
own PostgreSQL container, and kills the server, the workers and the database while
runs are in the middle of a call. Every run has to complete, and no call may run again
after its result was recorded. It also removes workflows in use and kills the server
while it deploys: a deployment has to be there as a whole or not at all. With
`--upgrade-from v0.4.0` it first runs that release, leaves a run in the middle of a
call, migrates and starts this one, which has to finish the run; CI upgrades from the
latest release.
