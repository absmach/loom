# Loom documentation

This directory is the canonical guide to the implementation currently in the repository. The
[product requirements](design/prd.md) describe the intended product, while the
[implementation plan](design/implementation-plan.md) records bootstrap scope and progress. When they
differ, the current-system guides and code describe what Loom does today.

## Choose a path

If you want to try Loom:

1. [Getting started](getting-started.md)
2. [Running Loom](operators/running-loom.md)
3. [CLI reference](operators/cli.md) or [TUI guide](operators/tui.md)
4. [Troubleshooting](operators/troubleshooting.md)

If you want to understand Loom:

1. [Core concepts](concepts.md)
2. [Architecture](architecture.md)
3. [Product requirements](design/prd.md)
4. [Architecture decisions](decisions/README.md)
5. [Agent integrations](development/agent-integrations.md)—implemented worker/model support and live results
6. [MCP servers and agent communication](design/mcp-servers.md)—implemented stdio tools, setup and remaining work

If you want to change Loom:

1. [Development setup](development/setup.md)
2. [Testing](development/testing.md)
3. [Adding an adapter](development/adding-an-adapter.md)
4. [Implementation plan](design/implementation-plan.md)

## Current boundaries

- Loom is single-user and has no login or user administration.
- `loom_store_ets` is the only store backend; state does not survive a VM restart.
- Worker execution is local through OS processes. Remote/container runtimes remain future work.
- The CLI and TUI connect to the running release over distributed Erlang RPC.
- Scheduling, validation, review, and merging are disabled unless enabled in project options.
- `scripts/run_e2e.sh` tests only OpenCode-to-Ollama connectivity; it does not run a Loom project.
- Four cloud workers passed the toy objective-to-merge test; local Phi-4 coding still fails. See the
  [integration guide](development/agent-integrations.md) and [live report](development/live-acceptance-2026-09-09.md).
- Loom provides opt-in MCP stdio connections for OpenCode and Claude workers. The
  [MCP document](design/mcp-servers.md) explains scoped tools and operator clarification; planning-side
  discovery, HTTP transport and project-level replanning remain unfinished.

Documentation should describe implemented behavior in the present tense and planned behavior as future
work. Avoid copying the PRD into operational guides.
