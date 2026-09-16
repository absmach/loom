# Loom

Loom is an Erlang/OTP library for embedding agent orchestration in your product.
Your application defines workflows, supplies workers and policies, and owns its
Loom instance. The engine provides workflow execution, dependencies, approval
gates, scoped queries and ordered events, with Mnesia as its durable store.

## Packages

| Package | Responsibility |
| --- | --- |
| `apps/loom_core` | Generic workflow execution, authorization and scheduling |
| `apps/loom_store` | Generic workflow storage and instance isolation |
| [Loom Elixir SDK](packages/loom_elixir/README.md) | Elixir supervision, Control API, queries and subscriptions |
| [Loom Dashboard](packages/loom_dashboard/README.md) | Optional embeddable Phoenix LiveView workflow explorer |
| [Loom Code](packages/loom_code/README.md) | Coding-agent application: repositories, agents, validation, review and merging |

The generic engine has no dependency on Loom Code. Coding functionality and its
record schema live in `packages/loom_code`, ready for a later repository split.
The [extraction decision](docs/internal/decisions/0005-loom-code-application.md)
documents the current compatibility runner and its remaining SDK migration.

## Embed Loom

```elixir
{:loom_elixir, path: "../loom/packages/loom_elixir"}
```

Follow the [SDK guide](packages/loom_elixir/README.md) or run the
[two-instance example](examples/embedded_host). For the dashboard, run the
[Phoenix host](examples/dashboard_host/README.md). SDK consumers need OTP 27+
and Elixir; they do not need the coding process helper, a model CLI or a C compiler.

The current native executor supports fixed workflows and registered **read-only**
operations. Atomic Mnesia transitions, durable effects and product integrations
remain on the [implementation plan](docs/internal/design/embedded-implementation-plan.md).
FluxMQ, Propeller and a standalone remote server are deferred.

## Develop

```sh
python3 scripts/check_architecture.py
rebar3 eunit
```

The root Rebar workspace also builds Loom Code and therefore requires a C compiler
for its process helper. `rebar3 escriptize` produces `_build/default/bin/loom-code`;
`rebar3 release` produces the `loom_code` release. The application can also be built
independently with Mix in `packages/loom_code`.

See [testing](docs/internal/testing.md), [validation](docs/internal/validation.md)
and [product architecture](docs/internal/design/loom-product.md).
