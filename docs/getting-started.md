# Getting started with Loom Code

This guide runs the Loom Code application. To embed the generic library, use the
[Elixir SDK](../packages/loom_elixir/README.md) or
[dashboard host](../examples/dashboard_host/README.md). Loom Code owns the coding
CLI/TUI and repository operations described below.

## Prerequisites

Required for the control plane:

- Linux with `/proc` mounted (local process supervision uses Linux subreaping)
- A C compiler (`cc`, or set `CC`) when building; the release includes the compiled helper
- Erlang/OTP with the standard `json` module
- rebar3
- Git

A live coding workflow also requires the commands selected by its configured adapters. The current
defaults use `claude` for planning and review and `opencode` for worker execution. Those programs must be
installed and authenticated independently; Loom does not manage their credentials.

## Build and test

From the repository root:

```sh
rebar3 eunit
rebar3 escriptize
rebar3 release
```

The commands produce two similarly named entrypoints:

- `_build/default/bin/loom-code` is the short-lived CLI/TUI client.
- `_build/default/rel/loom_code/bin/loom_code` manages the long-running OTP release.

## Start the control plane

Start the release in the foreground:

```sh
_build/default/rel/loom_code/bin/loom_code foreground
```

In another terminal, verify that it is reachable:

```sh
_build/default/rel/loom_code/bin/loom_code ping
_build/default/bin/loom-code projects
```

The expected first response from `loom-code projects` is `No projects.` Open the terminal interface with:

```sh
_build/default/bin/loom-code tui
```

Stop a foreground node by terminating that process, or from another terminal with:

```sh
_build/default/rel/loom_code/bin/loom_code stop
```

## Node connection

The release uses the short node name `loom` and cookie `loom_cookie` from `config/vm.args`. The client
derives the local hostname and connects to `loom@<short-hostname>`. Override either value when needed:

```sh
LOOM_NODE=loom@host LOOM_COOKIE=another_cookie _build/default/bin/loom-code projects
```

The cookie is an Erlang node credential. It is not an operator login and does not create user identities.

## Prepare an objective

Objective documents are Markdown. These sections are required:

- `Objective`
- `Constraints`
- `Non-Goals`
- `Acceptance Criteria`
- `Requested By`

`Suggested Decomposition` is optional. `Autonomy Level` is optional and defaults to `supervised`; valid
values are `supervised` and `trusted`.

```markdown
# Objective

Add a machine-readable health endpoint.

## Constraints

- Preserve the existing public API.
- Add automated tests.

## Non-Goals

- Do not add authentication.

## Acceptance Criteria

- The endpoint reports healthy and degraded states.
- All tests pass.

## Requested By

alice

## Autonomy Level

supervised
```

Unknown headings are ignored. List sections accept Markdown bullets or numbered items.
The repository's [toy objective](../packages/loom_code/test/fixtures/toy_objective.md) is a complete example.

## Before submitting

The checked-in `config/sys.config` starts the control plane with defaults. A submission will invoke the
configured planner, but task scheduling, repository worktrees, validation, review, and merging remain
disabled unless their project options are configured. For a real workflow, first configure the target
repository and enabled stages as described in [Configuration](configuration.md).

Enable [automatic repair](configuration.md#automatic-repair-and-replanning) for bounded
failure-driven replanning, and [objective acceptance](configuration.md#objective-acceptance)
to check the original criteria after integration. Both are opt-in. Without objective
acceptance, project completion checks the current task graph and configured merge gate.

Then rebuild/restart the release and submit:

```sh
_build/default/bin/loom-code submit path/to/objective.md
```

The command returns a generated project ID. Use it to inspect the project:

```sh
_build/default/bin/loom-code status project-1
_build/default/bin/loom-code tui
```

Because the current ETS store is ephemeral, stopping the VM discards submitted projects and operational
history.

## Next steps

- Learn the lifecycle in [Core concepts](concepts.md).
- Configure a repository in [Configuration](configuration.md).
- Learn operator actions in the [TUI guide](tui.md).
- Enable shared findings and questions with [MCP](mcp.md).
