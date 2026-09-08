# Loom

Loom is an Erlang/OTP orchestration engine for collaborative software engineering—an AI coding-agent
factory. It accepts externally planned JSON task graphs, schedules isolated workers, validates
and reviews their work, coordinates Git merges, and brings exceptional cases back to an operator.

Loom manages coding agents; it does not generate code itself.

## Status

Loom is pre-MVP. The control plane, local execution runtime, OpenCode/Claude adapters, CLI, and terminal
operations UI are implemented and covered by unit and integration tests. The default store is in-memory
ETS, restart recovery is not implemented, and the full live objective run remains an explicit acceptance
milestone.

The current interface is single-user. The Erlang distribution cookie authenticates nodes, not people;
there is no login or user-management system.

## Architectural direction

The accepted next architecture makes Loom consume external JSON task graphs. Tito, a separate Rust AI
Marshal developed outside this repository, owns planning and replanning. Loom will execute through Propeller and
extended Proplets, using Atom and FluxMQ, with Docker Compose as the development deployment foundation
and PostgreSQL for durable state. Review, testing and integration become ordinary role-configured tasks.

The immediate target is full Loom functionality and real Propeller integration, tested with JSON plans
and a small scripted external client. Tito implementation is outside this repository’s scope.

JSON admission has replaced the internal planner. Propeller execution, durable storage and the expanded
job/revision/artifact implementation remain in progress. Expanded [JSON contracts](contracts/README.md)
and semantic checks are available; live submission still uses the initial admission profile. The execution pipeline still uses the bootstrap architecture.
See the [PRD](docs/design/prd.md), [migration plan](docs/design/implementation-plan.md), and
[decision record](docs/decisions/0002-external-planning-and-propeller-execution.md).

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
- [Implementation plan](docs/design/implementation-plan.md)—migration milestones and acceptance checks

## Repository layout

```text
apps/       Erlang/OTP umbrella applications
config/     release configuration and VM arguments
docs/       user, operator, architecture, and development documentation
scripts/    bounded development and connectivity probes
test/       cross-application fixtures
```

## External plan smoke test

Enable the optional loopback HTTP listener with `{http, #{enabled => true, port => 8080}}` in the
`loom` application configuration, rebuild and start the release, then run:

```sh
python3 scripts/plan_smoke.py
```

This exercises JSON submission, replay, conflict rejection, invalid graph rejection and status queries.
It tests admission only; it does not launch a coding harness or validate Propeller execution.
See [getting started](docs/getting-started.md) for CLI submission.
