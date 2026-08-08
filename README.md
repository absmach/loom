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
rebar3 release
```

The CLI is built at `_build/default/bin/loom` and connects to the running `loom` release node. Use
`LOOM_NODE` and `LOOM_COOKIE` to override the default local node and cookie.

```
_build/default/bin/loom submit objective.md
_build/default/bin/loom status <project-id>
_build/default/bin/loom approve <task-id>
_build/default/bin/loom projects
_build/default/bin/loom tui
```

`loom tui` opens the optional single-user operations view, implemented as the separate `loom_tui` OTP
application inside this umbrella. The `loom_cli` application remains its command and RPC entrypoint. The
view puts attention items first, then exposes project/task state, capacity, active execution placement,
retained log tails, validation/review history, and confirmation-gated approve, cancel, retry, and abandon
actions. Use `j`/`k` to move, `Enter` to inspect, `b` to go back, and `q` to quit. When stdout is not a
terminal it prints a one-shot overview.

## Small OpenCode/Ollama smoke test

Start with the narrowest live integration test: one no-tools OpenCode response using Ollama's
`qwen2.5-coder:0.5b` model (about 398 MB). Install the model once, then run:

```
ollama pull qwen2.5-coder:0.5b
scripts/run_e2e.sh
```

The runner does not start Loom, call Claude, or let the model use tools. It starts a private Ollama
server with a small context, one loaded model, one parallel request, quantized KV cache, and immediate
model unload. OpenCode requests one exact response token and the script verifies it. This proves the
OpenCode-to-Ollama connection without treating a 0.5B model as a capable coding agent.

Set `LOOM_E2E_PULL=1` to let the runner pull a missing model. Set `LOOM_E2E_KEEP=1` to retain its
temporary workspace for debugging. `LOOM_OLLAMA_MODEL` and `LOOM_OLLAMA_HOST` override the model or
connect the test to an already-running Ollama server.
