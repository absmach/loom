# Loom

Loom is an Erlang/OTP workflow platform for applications that coordinate agents,
services and human decisions. Run it as a shared HTTP service with independent
workers, or embed it through the Elixir SDK. Your application owns authentication,
business operations and agent/provider choices; Loom owns workflow state,
scheduling, approvals and retained execution evidence.

**Latest tagged release: [v0.3.1](docs/releases/v0.3.1.md).** Guides in this checkout
track `main`. To reproduce the tagged
release, read the documentation from that tag. PostgreSQL is the only durable store;
explicit ETS instances are available for disposable tests.

## Start locally

You need Docker Engine with Compose v2, Python 3 and OpenSSL. No local Elixir toolchain,
model account or sibling repository is needed for the containerized demo.

```sh
git clone https://github.com/absmach/loom.git
cd loom
python3 scripts/compose.py up
```

It prints a token. Open **http://localhost:4117**, sign in with it, and start the workflow
`sample`. The API and the MCP endpoint for agents are on the same port. See
[Getting started](docs/getting-started.md) for state, credentials, upgrades and shutdown.

## Find the right guide

| Task | Guide |
| --- | --- |
| Run your own workflows durably, with no Elixir | [Run Loom for your workflows](docs/durable-server.md) |
| Learn Loom step by step | [Illustrated user handbook](docs/user/guide.md), also built into the dashboard |
| Create, validate, test and deploy a workflow | [Authoring](docs/authoring.md) |
| Connect an agent or command-line client | [CLI and MCP tools](docs/tools.md) |
| Understand scopes, attempts, effects and recovery | [Concepts](docs/concepts.md) |
| Operate runs, approvals and settings | [Dashboard](docs/dashboard.md) |
| Integrate the shared service and workers | [Server](packages/loom_server/README.md), [HTTP API](packages/loom_server/API.md), [client](packages/loom_client/README.md), [Python worker SDK](packages/loom_python/README.md), [JavaScript SDK](packages/loom_js/README.md), [Go SDK](packages/loom_go/README.md) |
| Embed the engine | [Embedding](docs/embedding.md) and [SDK reference](packages/loom_elixir/README.md) |
| Integrate Airlock execution and verified usage | [Runtime admission](docs/runtime-admission.md), [accounting architecture](docs/internal/execution-accounting.md) |
| Run coding agents in Git worktrees | [Loom Code and agent adapters](docs/coding-workflows.md) |
| Configure, deploy and recover a host | [Configuration](docs/configuration.md), [operations](docs/operations.md), [HA](docs/high-availability.md) |
| Change Loom itself | [Contributing](CONTRIBUTING.md) and [developer guide](docs/internal/development.md) |

The [documentation index](docs/README.md) lists the remaining task guides and package
references. [Current status and roadmap](docs/internal/roadmap.md) separates shipped
features from follow-up work. Historical plans are kept in the [archive](docs/archive/README.md).

## Components

| Component | Responsibility |
| --- | --- |
| `apps/loom_core` | Workflow execution, authorization, scheduling and queries |
| `apps/loom_store` | PostgreSQL state, transactions, ownership and explicit ETS fixtures |
| `apps/loom_trace` | Optional OpenTelemetry propagation and spans |
| [Elixir SDK](packages/loom_elixir/README.md) | Public facades, builders, behaviours and host helpers |
| [Server](packages/loom_server/README.md) / [Client](packages/loom_client/README.md) | Authenticated HTTP APIs and engine-independent applications/workers |
| [Service](packages/loom_service/README.md) | The durable server for a folder of workflows, as a release and Docker image |
| [Python worker SDK](packages/loom_python/README.md) | Standard-library Python workers with journaled steps, sleeps, waits, child runs, output streams and an OpenAI Agents SDK adapter |
| [JavaScript/TypeScript SDK](packages/loom_js/README.md) | Dependency-free run client, resumable stream reader (also in browsers), remote worker or push handler for HTTP functions with journaled steps, and a Vercel AI SDK adapter |
| [Go SDK](packages/loom_go/README.md) | Standard-library Go workers with journaled steps, pauses, the run inbox, child runs, output streams and lifecycle hooks |
| [Authoring](packages/loom_authoring/README.md) | Development commands, diagnostics and deterministic fixtures |
| [Dashboard](packages/loom_dashboard/README.md) | Embeddable Phoenix LiveView interface |
| [Airlock](packages/loom_airlock/README.md) | Optional execution/gateway adapter; needs a compatible Airlock checkout |
| [Loom Code](packages/loom_code/README.md) | Coding workflows, agent adapters, validation and gated local publication |

The engine supports dependencies, approval gates, bounded loops, named signals and
child workflows. Runtime admission, verified accounting, archives, controlled restore
and opt-in coordinator failover have bounded qualification records. Unknown external
effects require evidence and explicit recovery; a restart does not authorize replay.

Packages are consumed from this repository by path, tag or pinned Git revision;
separate Hex packages and public container images are not published. Keep the full
checkout for sibling dependencies. See the release notes for toolchain and tested
limits. Jarvis is a future application in a separate repository; Atomic production
migration and live provider acceptance are deferred integration work.
