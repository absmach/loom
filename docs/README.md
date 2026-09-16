# Loom documentation

Loom turns a written objective into tasks executed by coding agents, then coordinates
validation, review, and integration. Start with the setup guide, then configure the
workflow for your repository.

For the agreed future direction, see [Loom product architecture](internal/design/loom-product.md):
embedded engine, Elixir SDK, optional dashboard and shared product integrations.
The [Elixir SDK guide](../packages/loom_elixir/README.md) covers the implemented
native workflow APIs and embedded consumer. The guides below cover the standalone
coding application; the dashboard and durable effects remain pending.

| Guide | What it covers |
| --- | --- |
| [Getting started](getting-started.md) | Build Loom, connect, and submit an objective |
| [Core concepts](concepts.md) | Projects, tasks, execution, capacity, and approval gates |
| [Configuration](configuration.md) | Repository settings, workflow stages, timeouts, and budgets |
| [Coding agents](agents.md) | Choose an agent, configure its model, and allow repository tools |
| [MCP](mcp.md) | Enable shared context, findings, questions, and blockers |
| [CLI reference](cli.md) | Commands and connection environment |
| [Terminal UI](tui.md) | Inspect work and handle operator actions |
| [Troubleshooting](troubleshooting.md) | Diagnose connection, agent, and workflow failures |

The default ETS backend stores state in memory. The optional
[Mnesia backend](configuration.md#durable-storage) persists workflow state and
supports coding restart reconstruction. Use the current deployment in a trusted
local environment.
[Automatic repair and follow-up replanning](configuration.md#automatic-repair-and-replanning)
and [independent objective acceptance](configuration.md#objective-acceptance) are
available as opt-in workflows. Acceptance can add missing work or escalate before
declaring success. Read-only embedded workflows are available through the SDK; external-effect
reconciliation remains planned work.

Contributor guides, architecture, plans, decisions, and historical test results are
kept in [Internal documentation](internal/README.md).
