# Development setup

Loom has no third-party rebar dependencies. It is an Erlang/OTP umbrella built with rebar3.

## Requirements

- Erlang/OTP with the standard `json` module
- rebar3
- Git
- a POSIX-like shell for the development script

External agent tools are optional for normal development. Install `claude`, `opencode`, and Ollama only
when exercising their concrete adapters or the bounded connectivity probe.

## Build

```sh
rebar3 compile
rebar3 eunit
rebar3 escriptize
rebar3 release
```

Generated artifacts live under `_build/` and should not be edited.

## Umbrella layout

```text
apps/loom_store/     records, store facade, ETS backend
apps/loom_core/      domain state machines and coordinators
apps/loom_runtime/   command execution contract and local runtime
apps/loom_adapters/  external agent and notification adapters
apps/loom/           top-level supervision and public API
apps/loom_tui/       terminal UI and backend contract
apps/loom_cli/       command parser, escript entrypoint, RPC clients
```

Each application follows normal rebar3 conventions:

```text
src/<application>.app.src
src/*.erl
include/*.hrl          optional
test/*_tests.erl
```

The shared domain records currently live in `apps/loom_store/include/loom_store.hrl`. Include them with
`-include_lib("loom_store/include/loom_store.hrl")` rather than relative paths.

## Running locally

Build the release and escript, then run them in separate terminals:

```sh
rebar3 escriptize
rebar3 release
_build/default/rel/loom/bin/loom foreground
```

```sh
_build/default/bin/loom projects
_build/default/bin/loom tui
```

Use `config/sys.config` for application options and `config/vm.args` for release-node settings. The
operator configuration shape is documented in [Running Loom](../operators/running-loom.md).

## Design conventions

- Keep process ownership explicit: one component should own each state transition or repository mutation.
- Put external tools behind behaviours and pass options as maps.
- Keep CLI/TUI presentation outside domain processes and access control-plane state through `loom_api`.
- Append events at the point that owns the domain fact.
- Preserve structured results from runtimes and adapters instead of reducing them to strings.
- Add focused EUnit coverage in the owning application and cross-application coverage only for wiring.
- Treat ETS as the current backend, not as the permanent persistence contract.

## Documentation changes

Update current-system documentation with behavior changes. Update the PRD only when target product scope
changes, and use an architecture decision record when a structural choice needs a durable rationale.

All Markdown links should be relative so the documentation works in repository browsers and local tools.
