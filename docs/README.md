# Loom documentation

Loom is a workflow engine and shared service for applications that coordinate agents,
services and human decisions. Your application owns authentication, workers and
business data. Loom owns workflow state, scheduling, approval gates and retained
execution evidence. PostgreSQL is the only durable backend; explicit ETS instances
are useful for disposable tests.

The first platform tag is **v0.1.0**. Read its
[release notes](releases/v0.1.0.md) for installation, upgrades and qualification limits.

## Choose a starting point

| You want to… | Start here |
| --- | --- |
| Create and diagnose a workflow as an agent | [Authoring quickstart](authoring.md) |
| Try a workflow in a browser without a model account | [Getting started](getting-started.md) |
| Understand runs, attempts, gates and recovery | [Core concepts](concepts.md) |
| Use the shared service and independent workers | [Server](../packages/loom_server/README.md) and [client](../packages/loom_client/README.md) |
| Build your first workflow and host operation | [Embedding Loom](embedding.md) |
| Operate runs and inspect evidence | [Dashboard guide](dashboard.md) |
| Connect PostgreSQL and configure an instance | [Configuration](configuration.md) |
| Run coding agents against a repository | [Loom Code](coding-workflows.md) and [agent adapters](agents.md) |
| Deploy, back up or recover a host | [Operations](operations.md) |
| Diagnose a failure | [Troubleshooting](troubleshooting.md) |
| Change Loom itself | [Developer guide](internal/development.md) |

## What is shipped

- **Workflow authoring:** schemas, scoped operation discovery, structured diagnostics,
  development commands and deterministic coding/document fixtures. See [Authoring](authoring.md).

- **Loom engine:** Erlang/OTP applications `loom_core` and `loom_store`.
- **Elixir SDK:** builders, commands, queries, subscriptions, effects and outbox
  helpers. See the [SDK reference](../packages/loom_elixir/README.md).
- **Loom Server and Client:** authenticated application/worker APIs, a packaged
  PostgreSQL host and independent supervised workers. See the [service reference](../packages/loom_server/README.md).
- **Loom Dashboard:** optional Phoenix LiveView views mounted inside your host.
  See the [integration reference](../packages/loom_dashboard/README.md).
- **Loom Code:** an Elixir application using the SDK for finite coding workflows.
  See the [package reference](../packages/loom_code/README.md).

The embedded SDK is called inside your application's BEAM VM. Loom Server exposes
registered workflows through HTTP/JSON and bounded SSE; the independent client
works without linking the engine. The Python JSON CLI and stdio MCP adapter expose
the current tool catalogue. The former Erlang `loom` CLI, TUI and objective-intake
service are retired; see [CLI](cli.md), [TUI](tui.md) and [MCP](mcp.md).

Agents are the primary authors/operators in the [platform product direction](internal/design/loom-platform-prd.md).
The platform CLI/MCP tools support discovery, authoring, validation, testing,
reviewed deployment and inspection. Their deterministic qualification is complete;
independent model-driven authoring trials remain deferred. See
[the authoring record](internal/design/authoring-batch1.md).

The packages are consumed from this repository through local paths, the `v0.1.0`
Git tag or a pinned Git revision; separate Hex packages are not published. The declared
SDK baseline is Elixir 1.17+ and OTP 27+, with the recorded qualification environment
using Elixir 1.20.2 and OTP 29. Minimum-version coverage is not a tested matrix.
The repository's PostgreSQL fixture pins PostgreSQL 18.6; current configuration
requires major 18 and a writable primary with direct sessions.

Migration to PostgreSQL is complete for the [recorded development scope](internal/pg6-release-qualification.md).
Large retained-history tiers, hour-long soaks and unrestricted production capacity
claims remain outside that evidence. Coordinator HA now has its own bounded
[two-candidate qualification](high-availability.md), with one PostgreSQL primary;
separate-host redundancy and database promotion need deployment-specific evidence.
The current runtime does not load
Mnesia. Existing legacy data uses the separate [offline migration tools](../tools/postgres_import/README.md).

Maintainer references, decisions and dated implementation history live in
[Internal documentation](internal/README.md). Those historical records do not
replace the current usage guides above.

[Storage lifecycle](storage-lifecycle.md) covers verified archives, retention, historical imports and controlled restore.
