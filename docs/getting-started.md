# Getting started

This guide builds Loom, starts an empty local control plane, connects the CLI and TUI, and explains what
is required before submitting an objective.

## Prerequisites

Required for the control plane:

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

- `_build/default/bin/loom` is the short-lived CLI/TUI client.
- `_build/default/rel/loom/bin/loom` manages the long-running OTP release.

## Start the control plane

Start the release in the foreground:

```sh
_build/default/rel/loom/bin/loom foreground
```

In another terminal, verify that it is reachable:

```sh
_build/default/rel/loom/bin/loom ping
_build/default/bin/loom projects
```

The expected first response from `loom projects` is `No projects.` Open the terminal interface with:

```sh
_build/default/bin/loom tui
```

Stop a foreground node by terminating that process, or from another terminal with:

```sh
_build/default/rel/loom/bin/loom stop
```

## Node connection

The release uses the short node name `loom` and cookie `loom_cookie` from `config/vm.args`. The client
derives the local hostname and connects to `loom@<short-hostname>`. Override either value when needed:

```sh
LOOM_NODE=loom@host LOOM_COOKIE=another_cookie _build/default/bin/loom projects
```

The cookie is an Erlang node credential. It is not an operator login and does not create user identities.

## Prepare a JSON plan

Planning is external to Loom. Use [the smoke plan](../examples/plans/smoke.json) and the
[experimental admission schema](../contracts/plan-admission.v1.schema.json). The initial subset accepts revision 1,
an objective, requester, plan ID and a task DAG. It rejects unsupported fields and duplicate JSON keys.
Identical `(requested_by, plan_id)` submissions replay the existing run; changed content conflicts.
This replay protection currently lasts only as long as the in-memory store.

The full target contract (roles, artifacts and plan deltas) is still being implemented.

## Before submitting

The checked-in `config/sys.config` starts the control plane with defaults. A submission validates and materializes the supplied graph without model calls, but task scheduling, repository worktrees, validation, review, and merging remain
disabled unless their project options are configured. For a real workflow, first configure the target
repository and enabled stages as described in [Running Loom](operators/running-loom.md).

Then rebuild/restart the release and submit:

```sh
_build/default/bin/loom submit examples/plans/smoke.json
```

The command returns a generated project ID. Use it to inspect the project:

```sh
_build/default/bin/loom status project-1
_build/default/bin/loom tui
```

Because the current ETS store is ephemeral, stopping the VM discards submitted projects and operational
history.

## Next steps

- Learn the lifecycle in [Core concepts](concepts.md).
- Configure a repository in [Running Loom](operators/running-loom.md).
- Learn operator actions in the [TUI guide](operators/tui.md).
- Run development checks from [Testing](development/testing.md).
