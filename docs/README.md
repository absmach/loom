# Loom documentation

These guides describe the current checkout. The latest tagged release is
[v0.5.0](releases/v0.5.0.md); its notes and retained evidence describe that release,
not later changes on `main`.

## Learn Loom

The [illustrated user handbook](user/guide.md) explains every main dashboard concept
and task in 23 chapters. It is built into the product at `<mount>/guide`, with
contextual help links, search, diagrams and print/PDF support. Start there if you
are learning to use Loom; use the references below for integration and operations.

## Use Loom

| Task | Canonical guide |
| --- | --- |
| Run the complete local demo | [Getting started](getting-started.md) |
| Run your own workflows on PostgreSQL, with no Elixir | [Run Loom for your workflows](durable-server.md) |
| Understand the execution model | [Concepts](concepts.md) |
| Author, validate, test and deploy workflows | [Authoring](authoring.md) |
| Connect CLI or MCP clients | [CLI and MCP tools](tools.md) |
| Operate the dashboard and settings | [Dashboard](dashboard.md) |
| Embed Loom in an Elixir host | [Embedding](embedding.md) |
| Run coding workflows and configure agent adapters | [Loom Code](coding-workflows.md) |
| Configure PostgreSQL and host instances | [Configuration](configuration.md) |
| Use loops, signals, children, leases and tracing | [Execution primitives](execution-primitives.md) |
| Encrypt run data so Loom stores only ciphertext | [Payload encryption](payload-encryption.md) |
| Deploy new worker code without moving running runs | [Worker versioning](worker-versioning.md) |
| Receive Stripe, GitHub, Slack and other signed webhooks as events | [Inbound webhooks](webhooks.md) |
| Configure pools, runtime bindings and Airlock | [Runtime admission](runtime-admission.md) |
| Understand execution accounting and billing boundaries | [Accounting and Airlock reference](internal/execution-accounting.md) |
| Schedule recurring work and handle timezones | [Scheduling](scheduling.md) |
| Deploy, back up and recover a host | [Operations](operations.md) |
| Drain a service, rotate credentials or retire namespaces | [Service operations](service-operations.md) |
| Archive, prune, import accounting or restore state | [Storage lifecycle](storage-lifecycle.md) |
| Deploy coordinator failover | [High availability](high-availability.md) |
| Test what happens when workers die, leases expire or results are lost | [Testing failure handling](testing-failures.md) |
| Diagnose failures | [Troubleshooting](troubleshooting.md) |

The quickstart is the recommended first run. A native Mix-based dashboard preview
is documented in [Development](internal/development.md#native-dashboard-preview).
The demo has synthetic operations and local authentication; it requires no model account.

## API and integration references

Package READMEs own their exact API and integration contracts. The guides above
explain tasks and link to these references instead of duplicating complete APIs.

- [SDK](../packages/loom_elixir/README.md)
- [Server integration](../packages/loom_server/README.md) and [HTTP API](../packages/loom_server/API.md)
- [Durable server for a folder of workflows](../packages/loom_service/README.md)
- [Independent client and workers](../packages/loom_client/README.md)
- [Python worker SDK](../packages/loom_python/README.md)
- [JavaScript/TypeScript SDK](../packages/loom_js/README.md)
- [Run remote operations in HTTP functions](push-endpoints.md)
- [Dashboard integration](../packages/loom_dashboard/README.md)
- [Authoring package](../packages/loom_authoring/README.md)
- [Airlock adapter](../packages/loom_airlock/README.md)
- [Loom Code package](../packages/loom_code/README.md)
- [PostgreSQL fixture](../examples/postgres/README.md)
- [Offline legacy migration](../tools/postgres_import/README.md)

## Develop and maintain Loom

[Internal documentation](internal/README.md) contains the current architecture,
development workflow, extension contracts, testing and one consolidated roadmap.
[Architecture decisions](internal/decisions/README.md) explain enduring choices.
[Qualification evidence](internal/qualification/README.md) retains dated test results.

Completed implementation plans, superseded designs and old rollout instructions
are in the [archive](archive/README.md). Archive documents explain history and
are not setup instructions or a current backlog. Retired CLI/TUI entry points are
summarized in [Retired interfaces](tools.md#retired-interfaces).

## Compatibility

The declared SDK baseline is Elixir 1.17+ / OTP 27+. Recorded release qualification
uses Elixir 1.20.2, OTP 29 and PostgreSQL 18.6; minimum-version coverage is not a
separate tested matrix. Current runtime storage requires schema **21**, a writable
PostgreSQL 18 primary and direct sessions. Mnesia is absent from runtime packages.
Optional integrations have their own prerequisites and evidence limits.
