# Loom

Loom is an Erlang/OTP orchestration engine for collaborative software engineering—an AI coding-agent
factory. It turns an objective into a dependency-aware task graph, schedules workers in Git worktrees, validates
and reviews their work, coordinates Git merges, and brings exceptional cases back to an operator.

Loom manages coding agents; it does not generate code itself.

## Status

Loom is pre-MVP. The control plane, local execution runtime, five coding-worker adapters, CLI and terminal
operations UI are implemented. Claude Code, Codex, Antigravity CLI and Mistral Vibe passed the real toy
objective through validation, review, approval, merge and notification. OpenCode/Phi-4 Mini can execute
a native tool call but still fails coding acceptance. Optional Ollama planner/reviewer adapters have
contract tests. See the [integration guide](docs/development/agent-integrations.md) and
[live evidence](docs/development/live-acceptance-2026-09-09.md).

The first MCP communication slice is implemented: scoped context/findings/questions/blockers over
stdio, with OpenCode discovery and a live Claude producer/consumer test. The default store is in-memory
ETS. Durable history, restart recovery, repository-aware planning and project-level replanning remain
unimplemented.

The current interface is single-user. The Erlang distribution cookie authenticates nodes, not people;
there is no login or user-management system.

## Product direction

Build one standalone Loom with its own Erlang planner and local process execution. The original planner
is restored and uses the configured agent adapter, Claude by default. It performs initial decomposition;
continuous replanning and durable recovery are still unfinished. Next work supplies repository context,
extends [MCP communication](docs/design/mcp-servers.md) into planning sessions, and
closes the bounded plan–execute–observe–replan loop.

See the [progress checklist](docs/design/implementation-plan.md#progress-checklist). Sandboxing and
additional machines are considered only when needed; there is no external-service migration to complete.

## Quick start

Requires Erlang/OTP, rebar3, and Git.

```sh
rebar3 eunit
rebar3 escriptize
rebar3 release
```

Start the Loom node in one terminal:

```sh
_build/default/rel/loom/bin/loom foreground
```

Use the client from another terminal:

```sh
_build/default/bin/loom projects
_build/default/bin/loom tui
```

The checked-in default configuration starts a safe, empty control plane. Scheduling, validation, review,
and merging are opt-in. See [Getting started](docs/getting-started.md) before submitting a real objective.

## Documentation

- [Documentation index](docs/README.md)—reading paths for operators, contributors, and evaluators
- [Getting started](docs/getting-started.md)—build, start, connect, and submit an objective
- [Core concepts](docs/concepts.md)—projects, tasks, executions, gates, and autonomy
- [Architecture](docs/architecture.md)—OTP applications, supervision, APIs, and data flow
- [Operator guides](docs/operators/running-loom.md)—configuration and daily operation
- [Development guides](docs/development/setup.md)—local setup, tests, and adapter development
- [Agent integrations](docs/development/agent-integrations.md)—new workers, model configuration, permissions, runtime fixes and acceptance tooling
- [MCP servers](docs/design/mcp-servers.md)—stdio setup, implemented tools, clarification lifecycle and remaining Phase 3 work
- [Product requirements](docs/design/prd.md)—target product and longer-term scope
- [Implementation plan](docs/design/implementation-plan.md)—current progress and remaining standalone work

## Repository layout

```text
apps/       Erlang/OTP umbrella applications
config/     release configuration and VM arguments
docs/       user, operator, architecture, and development documentation
scripts/    bounded development and connectivity probes
test/       cross-application fixtures
```
