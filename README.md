# Loom

Loom is an Erlang/OTP orchestration engine for collaborative software engineering—an AI coding-agent
factory. It turns an objective into a dependency-aware task graph, schedules workers in Git worktrees, validates
and reviews their work, coordinates Git merges, and brings exceptional cases back to an operator.

Loom manages coding agents; it does not generate code itself.

## Status

Loom is pre-MVP. The control plane, local execution runtime, OpenCode/Claude adapters, CLI, and terminal
operations UI are implemented and covered by unit and integration tests. The default store is in-memory
ETS, restart recovery is not implemented, and the full live objective run remains an explicit acceptance
milestone.

The current interface is single-user. The Erlang distribution cookie authenticates nodes, not people;
there is no login or user-management system.

## Product direction

Build one standalone Loom with its own Erlang planner and local process execution. The original planner
is restored and uses the configured agent adapter, Claude by default. It performs initial decomposition;
continuous replanning and durable recovery are still unfinished. The next acceptance step is a real
objective through the local worker, validation, review, approval and merge workflow.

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
