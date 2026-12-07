# Dashboard example host

This Phoenix host demonstrates embedded Loom, the dashboard, SQL effects, scoped
workspaces and host-owned administration. The local Compose profile also exposes
the shared service API. All built-in samples are deterministic; none calls a paid
model or launches a coding agent.

## Start and inspect

Use the [Compose quickstart](../../docs/getting-started.md) for the packaged stack,
or the [native preview walkthrough](../../docs/internal/development.md#native-dashboard-preview)
when editing Elixir code. Both retain a private PostgreSQL database and receipt
authority. Do not create a second owner against an existing preview.

The preview UI is at **http://localhost:4116/loom**. The managed launcher disables
automatic seeding; open **Runs → Start a sample run** in Studio to create one. The
[dashboard guide](../../docs/dashboard.md) owns navigation, approval, retry,
scheduling, evidence and settings instructions.

## Runtime configuration

These are host-specific settings in [runtime.exs](config/runtime.exs). The managed
preview helper supplies its own environment; setting arbitrary shell variables
before invoking that helper is not a general configuration mechanism. For a
separately provisioned host, supply these variables directly to its process.

| Setting | Meaning |
| --- | --- |
| `PHX_SERVER` | `1` or `true` starts the Phoenix HTTP server. |
| `PORT`, `LOOM_HTTP_IP` | Direct host defaults are 4105 and 127.0.0.1; the preview helper selects 4116. |
| `LOOM_APPLICATION_NAME`, `LOOM_ENVIRONMENT` | Workflow-catalog labels; local defaults are `Loom` and `Local`. Separate from workspace names and scope IDs. Compose forwards both. |
| `LOOM_STORAGE` | `postgres` only. |
| `LOOM_PG_HOST`, `LOOM_PG_DATABASE`, `LOOM_PG_USERNAME` | Required runtime connection identity. |
| `LOOM_PG_PORT` | Database port, default 5432. |
| `LOOM_PG_PASSWORD_FILE` | Preferred password source. A missing/invalid configured file fails without falling back. |
| `LOOM_PG_PASSWORD` | Password fallback only when no file is configured. |
| `LOOM_PG_TLS`, `LOOM_PG_CA_FILE` | TLS verification is the default; optional CA file. `local` permits plaintext only on literal loopback addresses. |
| `LOOM_RECEIPT_KEY_FILE` | Retained receipt/signing authority: 64 lowercase hexadecimal characters. Preserve across restarts and restores. |
| `LOOM_SESSION_KEY_FILE` | Optional retained Phoenix session key. |
| `LOOM_SERVICE_PORT` | Enables the application/worker service listener; requires `LOOM_APP_TOKEN_FILE` and `LOOM_WORKER_TOKEN_FILE`. Hides the ephemeral Sandbox workspace. |
| `LOOM_WORKFLOWS` | With the service listener: a [folder of workflows](../../docs/durable-server.md#the-folder) to serve next to the samples. |
| `LOOM_DEMO_SEED` | `true` explicitly seeds demonstration runs; default `false`. |
| `LOOM_BUDGET_MICROUNITS` | Optional initial runtime budget. Persisted changes take precedence on restart. |
| `LOOM_EVENT_HISTORY_LIMIT` | Optional event window for new runs; does not prune receipts or arbitrary history. |
| `LOOM_RESTART_RECOVERY` | `automatic` (default) resumes runs that can resume safely after a restart; `explicit` suspends every active run for an operator to continue. Pinned on each run when it is submitted. |

The host uses an eight-connection PostgreSQL pool. See [Configuration](../../docs/configuration.md)
for engine connection bounds and [Operations](../../docs/operations.md) for secret,
backup and upgrade responsibilities.

## Database and effects

Apply engine schema **20**, runtime grants and the host's business migrations
explicitly before startup. Host schema **2** comprises
[effects](priv/postgres/0001_host_effects.sql) and
[administration](priv/postgres/0002_administration.sql). On a managed preview, stop
the host, run `python3 scripts/preview_postgres.py prepare --state YOUR_STATE_DIRECTORY`
from the repository root, then restart. This verifies existing checksums and applies
additive migrations; it does not reset workflows. Runtime credentials cannot create
tables. Never substitute a new receipt key to bypass an authority error.

Draft writes and completion receipts commit in one SQL Effects transaction. Restore
must preserve business tables, engine state and signing authority consistently.
A crash may leave work suspended pending inspection; restart is not permission to
repeat an uncertain effect. See [Effects](../../packages/loom_elixir/README.md#effectful-operations).

## Workspaces and permissions

Studio and Review workspace use separate native scopes in one durable
instance. Sandbox uses a separate explicit ETS instance and resets on restart;
its administration records remain in PostgreSQL. The service-enabled local profile
hides Sandbox. The sample submission form and `/demo/metrics` target Studio.

[Access](lib/dashboard_host/access.ex) implements navigation and target resolution.
The loopback fixture identity starts as owner. Viewers inspect; operators submit
and control workflows/schedules; owners also manage membership, webhooks and
instance limits. Artifact downloads independently recheck workspace membership,
attempt access and artifact policy. Production hosts must replace the demo session
and membership resolver with their authenticated account authority.

Settings has General, Appearance, Members & access, Integrations, Execution & limits,
Data & retention, and Change history. General persists the workspace display name;
appearance preferences are browser-local. Operational sections link to existing
controls. Retention and redaction describe host configuration; they do not pretend
to offer unimplemented mutation APIs.

## Deterministic fixtures

The [demo module](lib/dashboard_host/demo.ex) owns fixture definitions and seeding.
Seed only disposable databases, never an existing user's preview to make a test pass.

| Fixture | What it demonstrates |
| --- | --- |
| Product brief and review | Draft evidence, approval, synthetic usage and report artifacts. |
| Recovered or remote draft | Inspect original attempt evidence before continuing host-submitted work. |
| Verified retry | A durable cancellation fence permits a separate retry attempt after inspection; both costs remain visible. Includes scheduled retry and cancellation. |
| Repair guard | Repeated candidates, unchanged progress and already satisfied output; retained fingerprints and counts. |
| Worker inventory | Synthetic healthy, degraded, stale and missing-heartbeat observations; these are not real worker utilization. |
| Budget and capacity | Explicit limits and admission state; local slots do not measure external capacity. |
| Recurring schedules | Authorized cron/interval changes and linked occurrences. Timezone behavior is defined in [Scheduling](../../docs/scheduling.md). |

Native telemetry is enabled. `/demo/metrics` returns Prometheus text only after
resolving the demo session and rechecking telemetry authority; responses disable
caching. Counters include all fixture scopes and reset on instance restart. Real
hosts supply their own scrape identity; the dashboard library mounts no scrape route.

## Signed webhook example

Webhooks bind an approved workflow template and start disabled. An owner-only,
`Cache-Control: no-store` credentials response describes the signing contract.
The signing key is derived from retained host authority and endpoint identity and
is never embedded in the dashboard catalog. Requests to `/hooks/:id` carry
`{id, type, input}`, reject timestamps outside five minutes and limit bodies to
64 KiB. An immutable event/command binding is stored before engine submission;
retrying an interrupted delivery recovers the same submission. Delivery history
links to the actual workflow. This feature does not send outgoing notifications.

## Build and verify

For a native release, from this directory:

```sh
mix deps.get
MIX_ENV=prod mix release
# Supply the runtime database and secret configuration above before starting:
PHX_SERVER=true _build/prod/rel/dashboard_host/bin/dashboard_host start
```

Prebuilt browser assets are included. Rebuild CSS/hooks using the
[dashboard development instructions](../../docs/internal/development.md#dashboard-development).

The [testing guide](../../docs/internal/testing.md) lists focused component, host,
recovery and browser checks. The disposable product check is
`python3 scripts/check_dashboard_product.py --output /tmp/loom-product-check`
from the repository root; it owns a fresh database and makes no provider calls.
Use a new output directory and optionally `CHROMIUM_PATH` for an installed browser.
Backup/PITR rehearsals and full release qualification are separate checks, not
required steps for opening the example.
