# Loom

Loom is an Erlang/OTP library for embedding agent orchestration in your product.
Your application defines workflows, supplies workers and policies, and owns its
Loom instance. The engine provides workflow execution, dependencies, approval
gates, scoped queries and ordered events, with PostgreSQL as its durable store.

## Packages

| Package | Responsibility |
| --- | --- |
| `apps/loom_core` | Generic workflow execution, authorization and scheduling |
| `apps/loom_store` | Generic workflow storage and instance isolation |
| [Loom Elixir SDK](packages/loom_elixir/README.md) | Elixir supervision, Control API, queries and subscriptions |
| [Loom Dashboard](packages/loom_dashboard/README.md) | Optional embeddable Phoenix LiveView workflow explorer |
| [Loom Code](packages/loom_code/README.md) | Coding-agent application: repositories, agents, validation, review and merging |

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

The native executor supports fixed workflows and explicitly classified operations.
Effects have flushed dispatch intentions and conservative suspension on interruption;
there is no automatic engine replay. Atomic PostgreSQL transitions, explicit reconciliation,
durable budget reservations and authorized accounting corrections are implemented.
Bulk controls, runtime limits and recurring UTC schedules are qualified under the
[D5 supported profile](docs/internal/d5-qualification.md). Full archival and receipt
expiry remain on the [implementation plan](docs/internal/design/embedded-implementation-plan.md).
FluxMQ and Propeller remain deferred; a shared service is planned below.

The accepted [product evolution](docs/internal/decisions/0009-shared-loom-service.md)
adds a planned **Loom Server** deployment mode: multiple independent agentic
applications share one orchestration service and a dashboard with scoped access,
while retaining their own workers and business rules. Embedded Loom remains
supported. The service APIs, distribution and shared-deployment qualification are
pending; the first milestone is two independent applications using one deployment.

## Dashboard direction

The [dashboard and engine roadmap](docs/internal/design/dashboard-roadmap.md) tracks
operator controls, execution evidence, recovery, fleet visibility and agent-specific
product extensions, with dated Oban Pro/Web and Hatchet comparisons.

## Develop

```sh
python3 scripts/check_architecture.py
python3 scripts/check_postgres_engine.py --output /tmp/loom-engine-check
```

The database-owning engine runner requires Docker Compose and uses only disposable
PostgreSQL databases. `scripts/check_pg8_release.py --output /tmp/loom-pg8-check`
runs the full release and operating matrix with a bounded load probe.

The root Rebar workspace builds only the generic Erlang library. Build and test
Loom Code with Mix in `packages/loom_code`; only that product requires a C compiler
for its Linux process cleanup helper.

See [testing](docs/internal/testing.md), [validation](docs/internal/validation.md)
and [product architecture](docs/internal/design/loom-product.md).
