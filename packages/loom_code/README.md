# Loom Code

The coding-agent application built alongside the generic Loom library. This package
owns repository inspection, planning, worktrees, coding-agent adapters, validation,
review, repair, approval, merging, coding notifications, MCP context and the CLI/TUI.
It will move to its own repository later.

## Build and run

From the repository root (Erlang/OTP 27+, Rebar3, Git and a C compiler):

```sh
rebar3 escriptize
rebar3 release
_build/default/rel/loom_code/bin/loom_code foreground
# In another terminal:
_build/default/bin/loom-code projects
_build/default/bin/loom-code submit /path/to/objective.md
_build/default/bin/loom-code tui
```

Or use the independent Elixir application (Elixir 1.17+):

```sh
cd packages/loom_code
mix deps.get
mix test
iex -S mix
```

```elixir
Loom.Code.projects()
Loom.Code.submit(File.read!("objective.md"))
Loom.Code.status(project_id)
```

`MIX_ENV=prod mix release` builds a `loom_code` release including its process helper.
The Elixir facade is new; existing Erlang implementation modules remain private to
this package. Both build systems compile the same runner and helper.

## Configuration and compatibility

- OTP application/configuration name: `loom_code` (formerly `loom`). Planner,
  capacity and notification configuration moves under that application name.
- Executable: `loom-code`; release directory: `loom_code`. The default distributed
  node and cookie remain compatible with the existing local RPC client.
- Erlang application facade: `loom_code_api`. Product task/coordinator/scheduler
  modules now use the `loom_code_` prefix. The generic library does not load them.
- Standalone records keep their original tuple layouts and physical Mnesia table
  names under the application's private `loom_code_store*` implementation.
  Existing `loom_store` backend configuration remains a compatibility fallback;
  new code can configure `loom_code_store` explicitly. This does not change the
  generic SDK's store. Keep instance IDs distinct when sharing a Mnesia schema.
- Coding fixtures and acceptance runners now live in this package's `test/fixtures`
  and `scripts` directories. Live runners require explicitly configured agents/models.

## Current engine boundary

The platform's generic core/store contain no coding states, schemas, Git commands,
agent adapters, planning context service or coding distribution. Importing the SDK
or dashboard does not compile or package this application.

**The existing coding runner is preserved as a compatibility implementation inside
Loom Code. It does not yet orchestrate its Git-changing operations through the
native workflow SDK.** It currently reuses the library's generic worker/job process
primitives, with product-owned coordination and persistence. The Mix application
also depends on the SDK for the target integration.

The SDK presently accepts only read-only registered operations. We do not relabel
coding writes as read-only. After atomic transitions and effect/cancellation support
are qualified, migrate coding steps to registered operations and delete the private
compatibility scheduler/task/store implementation. The end state is one workflow
engine for all products. See [ADR 0005](../../docs/internal/decisions/0005-loom-code-application.md).

## Checks

```sh
# From the repository root:
python3 scripts/check_architecture.py
rebar3 eunit
rebar3 xref
# From this package:
mix test
mix format --check-formatted
```

The relocated Erlang suite covers the existing coding behavior; the Elixir test
covers the new application facade. Paid/live model fixtures are not part of these checks.
