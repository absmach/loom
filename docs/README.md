# Loom documentation

Loom turns a written objective into tasks executed by coding agents, then coordinates
validation, review, and integration. Start with the setup guide, then configure the
workflow for your repository.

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

Loom currently stores state in memory. Stopping the node loses projects and their
operational history. Use it in a trusted local environment.
[Automatic repair and follow-up replanning](configuration.md#automatic-repair-and-replanning)
and [independent objective acceptance](configuration.md#objective-acceptance) are
available as opt-in workflows. Acceptance can add missing work or escalate before
declaring success. Durable recovery remains unfinished.

Contributor guides, architecture, plans, decisions, and historical test results are
kept in [Internal documentation](internal/README.md).
