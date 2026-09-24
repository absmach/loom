# Loom documentation

Loom turns a written objective into tasks executed by coding agents, then coordinates
validation, review, and integration. Start with the setup guide, then configure the
workflow for your repository.

For embedding, start with the [Elixir SDK guide](../packages/loom_elixir/README.md)
and [Dashboard guide](../packages/loom_dashboard/README.md). Native workflow controls,
durable effects, runtime limits and recurring UTC schedules are implemented under
the [D5 supported profile](internal/d5-qualification.md).
[Loom Code](../packages/loom_code/README.md) is the coding application on the same SDK.
The guides below describe coding workflows and standalone interfaces;
[product architecture](internal/design/loom-product.md) records the shared direction.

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
[PostgreSQL backend](configuration.md#durable-storage) persists workflow state and
supports coding restart reconstruction. Use the current deployment in a trusted
local environment.
[Automatic repair and follow-up replanning](configuration.md#automatic-repair-and-replanning)
and [independent objective acceptance](configuration.md#objective-acceptance) are
available as opt-in workflows. Acceptance can add missing work or escalate before
declaring success. Embedded workflows support explicit effect reconciliation,
verified retry and conservative recovery; see the [SDK guide](../packages/loom_elixir/README.md)
for the supported contracts.

Contributor guides, architecture, plans, decisions, and historical test results are
kept in [Internal documentation](internal/README.md).
