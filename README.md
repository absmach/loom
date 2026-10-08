# Loom

Loom is an Erlang/OTP workflow platform for agentic applications, available through
a shared service or an embedded library. Your application defines workflows and
supplies product operations and policies. The engine provides workflow execution,
dependencies, approval gates, scoped queries and ordered events, with PostgreSQL
as its durable store.

**Release: v0.1.0.** See the [release notes](docs/releases/v0.1.0.md) for
installation, qualification and supported limits. Applications such as the planned
Jarvis coordinator can build on Loom's public interfaces in separate repositories.

**Product direction:** agents are the primary workflow authors and operators.
Making workflows easy for agents to create, validate, test, deploy and diagnose is
a central goal, alongside reliable execution. Humans retain intent, policy and
oversight. See the [platform PRD](docs/internal/design/loom-platform-prd.md) and
[agent authoring plan](docs/internal/design/agent-authoring-plan.md) for requirements,
current foundations and planned tooling.

## Start here

- [Author a workflow](docs/authoring.md): scaffold, validate, test, deploy and inspect workflows, including loops, signals and children.

- [Run the local Docker Compose stack](docs/docker-compose.md): API, dashboard, PostgreSQL and an independent sample worker.
- [Try Loom in a browser](docs/getting-started.md): a local PostgreSQL demo with no model account.
- [Use the shared service](packages/loom_server/README.md): authenticated APIs, an independent client and supervised remote workers.
- [Embed a workflow](docs/embedding.md): runnable SDK tutorial and durable host integration.
- [Use Loom Code](docs/coding-workflows.md): agents, Git worktrees, review and gated publication.
- [Read the user guides](docs/README.md): concepts, dashboard, configuration, operations and troubleshooting.
- [Develop Loom](docs/internal/development.md): package ownership, implementation workflow and focused tests.

## Packages

| Package | Responsibility |
| --- | --- |
| `loom_authoring` | Development commands and deterministic authoring fixtures; [quickstart](docs/authoring.md). |
| `apps/loom_core` | Generic workflow execution, authorization and scheduling |
| `apps/loom_store` | Generic workflow storage and instance isolation |
| [Loom Elixir SDK](packages/loom_elixir/README.md) | Elixir supervision, Control API, queries and subscriptions |
| [Loom Server](packages/loom_server/README.md) | Authenticated application/worker APIs and packaged PostgreSQL host |
| [Loom Client](packages/loom_client/README.md) | Engine-independent Elixir HTTP client |
| [Loom Airlock](packages/loom_airlock/README.md) | Airlock session execution, cleanup evidence and model gateway accounting |
| [Loom Dashboard](packages/loom_dashboard/README.md) | Optional embeddable Phoenix LiveView workflow explorer |
| [Loom Code](packages/loom_code/README.md) | Coding-agent application: repositories, agents, validation, review and gated local publication |

The generic engine has no dependency on Loom Code. Loom Code is an Elixir application
using the same public SDK as every other product, ready for a later repository
split. The [application decision](docs/internal/decisions/0006-native-elixir-loom-code.md)
documents that boundary and the removal of its private compatibility engine.

## Embed Loom

```elixir
{:loom_elixir, path: "../loom/packages/loom_elixir"}
```

Follow the [SDK guide](packages/loom_elixir/README.md) or run the
[two-instance example](examples/embedded_host). For the dashboard, run the
[Phoenix host](examples/dashboard_host/README.md). SDK consumers need OTP 27+
and Elixir; they do not need the coding process helper, a model CLI or a C compiler.
The [remote host example](examples/remote_host/README.md) connects a durable sender
outbox and authenticated loopback receiver through submit, inspect and cancel adapters.

The native executor supports workflows with dependencies, bounded loops, named signals,
child workflows and explicitly classified operations.
Effects have flushed dispatch intentions and conservative suspension on interruption;
there is no automatic engine replay. Atomic PostgreSQL transitions, explicit reconciliation,
durable budget reservations and authorized accounting corrections are implemented.
Bulk controls, runtime limits and recurring timezone schedules are implemented.
[Storage lifecycle](docs/storage-lifecycle.md) covers verified archival and controlled
restore; [service operations](docs/service-operations.md) covers receipt retirement,
drain and recovery. Qualification remains bounded to the documented profiles.
FluxMQ and Propeller remain deferred; the shared-service profile is described below.

The accepted [product evolution](docs/internal/decisions/0009-shared-loom-service.md)
defines the **Loom Server** deployment mode: multiple independent agentic
applications share one orchestration service and a dashboard with scoped access,
while retaining their own workers and business rules. Embedded Loom remains
supported. Application APIs, a PostgreSQL service release and the first remote-worker
protocol are implemented and qualified across separate VMs. Worker fleet routing,
restart reattachment and optional coordinator failover are available. Application
production cutovers and target-provider qualification remain separate work. The
[complete implementation roadmap](docs/internal/design/loom-completion-plan.md)
covers the backbone, older deferred work and Atomic integration. The
[API coverage ledger](docs/internal/design/service-api-coverage.md) tracks
all 52 existing facade methods, capability discovery and eleven worker command APIs, fleet inventory and four lease APIs,
and distinguishes them from future orchestration contracts. See the
[service/worker qualification](docs/internal/service-worker-qualification.md) for evidence and limits.

## Dashboard direction

The [dashboard and engine roadmap](docs/internal/design/dashboard-roadmap.md) tracks
operator controls, execution evidence, recovery, fleet visibility and agent-specific
product extensions, with dated Oban Pro/Web and Hatchet comparisons.

## Develop

```sh
rebar3 compile
python3 scripts/check_architecture.py
(cd packages/loom_elixir && mix deps.get && mix run ../../docs/examples/first_workflow.exs)
```

The root Rebar workspace builds the generic Erlang library. The SDK tutorial uses
explicit disposable ETS; durable hosts use PostgreSQL. Build Loom Code with Mix in
`packages/loom_code`; only that product needs a C compiler for its Linux process guard.

See [Contributing](CONTRIBUTING.md), [development](docs/internal/development.md),
[current architecture](docs/internal/architecture.md) and
[focused testing](docs/internal/testing.md). PostgreSQL integration runners own
disposable databases; full release/operating/load matrices are separate tasks, not
the default development loop.

See [execution primitives](docs/execution-primitives.md) for bounded loops, named signals, native child
workflows, stable-call accounting, resource fencing, worker inventory and tracing.

S4 adds named remote pools, durable runtime bindings, the Airlock worker/gateway
adapter and schedule overlap prevention. See [runtime admission](docs/runtime-admission.md)
for schema 12, public APIs, configuration and supported qualification limits.

S5 adds schema 13 and 18 lifecycle methods for verified archives, account quotas,
historical accounting imports and controlled restore. See [storage lifecycle](docs/storage-lifecycle.md)
for client examples, host configuration and the settled-checkpoint restore boundary.

S6 adds schema 14, active-checkpoint settlement, permanent namespace retirement,
safe identity expiry, resumable archive cleanup, durable service drain/readiness,
file-backed credential rotation and remote operator controls. The public catalogue
now has 105 HTTP operations. See the [operations runbook](docs/service-operations.md)
and [S6 delivery record](docs/internal/design/s6-service-release.md) for the qualified
single-owner envelope and remaining product integration work.

Automatic coordinator failover is available through [the HA host](docs/high-availability.md),
with PostgreSQL ownership fencing and an explicitly qualified deployment profile.
