# Loom

Loom coordinates coding agents from a written objective to reviewed, merged changes.
It breaks work into dependent tasks, runs agents in Git worktrees, and manages
validation, review, operator approval, and shared worker capacity.

Loom runs locally as an Erlang/OTP application, with a command-line client and
terminal UI. Workers can use OpenCode, Claude Code, Codex, Antigravity CLI, or Mistral
Vibe. The selected agent manages its model and provider connection.

## Get started

On Linux, install Erlang/OTP with the standard `json` module, rebar3, Git, and a C
compiler (`cc`, or set `CC`). From the repository root:

```sh
rebar3 escriptize
rebar3 release
_build/default/rel/loom/bin/loom foreground
```

In another terminal:

```sh
_build/default/bin/loom projects
_build/default/bin/loom tui
```

Follow [Getting started](docs/getting-started.md) to configure a repository and submit
an objective. Coding workflows require separately installed and authenticated agent CLIs.

## Documentation

- [Getting started](docs/getting-started.md) — build, run, and submit an objective
- [Core concepts](docs/concepts.md) — tasks, executions, dependencies, and approval
- [Configuration](docs/configuration.md) — repositories, workflow stages, and limits
- [Coding agents](docs/agents.md) — agent selection, models, and permissions
- [MCP](docs/mcp.md) — shared context and questions between workers and operators
- [CLI reference](docs/cli.md) and [Terminal UI](docs/tui.md) — daily operation
- [Troubleshooting](docs/troubleshooting.md) — connection and workflow problems

## Project status

Loom is pre-MVP. Repository-aware initial planning, task execution, validation, review,
supervised or trusted merging, scoped MCP tools, and bounded automatic repair with
follow-up replanning are implemented. Repair is [opt-in](docs/configuration.md#automatic-repair-and-replanning);
it preserves task history and approval gates. State is currently held in memory and
is lost when the node stops. [Objective acceptance](docs/configuration.md#objective-acceptance)
is available as an opt-in gate. Local commands now have bounded output and descendant
cleanup on exit, timeout, and worker cancellation. Durable state and restart
reconciliation remain unfinished.

The current deployment assumes a trusted local user. Git worktrees separate changes;
they do not provide an operating-system security sandbox.

Maintainer setup, architecture, design decisions, plans, and validation history live
in [docs/internal](docs/internal/README.md).
