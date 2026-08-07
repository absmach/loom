# Loom

An Erlang/OTP orchestration engine for collaborative software engineering — an AI Coding Agent Factory.

Loom coordinates multiple independent coding agents (Claude Code, Codex, ...) to solve a single
engineering objective by decomposing it into a dependency-aware task graph and executing it safely in
parallel, each task isolated in its own Git worktree. Loom does not generate code — it manages work.

See:

- [`Product Requirements Document (PRD).md`](Product%20Requirements%20Document%20(PRD).md) — vision,
  architecture, and full MVP scope.
- [`Implementation Plan.md`](Implementation%20Plan.md) — how the MVP is being built, phase by phase.

## Status

Pre-MVP. Currently bootstrapping the control plane by hand (Erlang/OTP umbrella under `apps/`) before
Loom exists to orchestrate its own further development.

## Build

Requires Erlang/OTP and [rebar3](https://rebar3.org).

```
rebar3 compile
rebar3 eunit
rebar3 escriptize
```

The CLI is built at `_build/default/bin/loom` and connects to the running `loom` release node. Use
`LOOM_NODE` and `LOOM_COOKIE` to override the default local node and cookie.

```
_build/default/bin/loom submit objective.md
_build/default/bin/loom status <project-id>
_build/default/bin/loom approve <task-id>
_build/default/bin/loom projects
```
