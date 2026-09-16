# Testing

Deterministic checks require no paid agents. Validation records belong in
[validation history](validation.md).

## Generic engine

From the repository root:

```sh
python3 scripts/check_architecture.py
rebar3 eunit
rebar3 xref
```

The root Rebar workspace contains only `loom_store` and `loom_core`. The boundary
check rejects coding dependencies in the engine, Erlang compatibility modules in
Loom Code, direct native-internal calls from the Elixir product, and private
product workflow storage/lifecycle implementations.

Tests cover protocol validation, workflow/gate commands, idempotency, scope,
authorization, capacity, Mnesia recovery and legacy generic record reading. Effect
fixtures additionally verify persisted intent envelopes, authenticated completion,
invalid results, revoked authority and uncertain cancellation for all effect classes.

## Loom Code

```sh
cd packages/loom_code
mix test
mix format --check-formatted mix.exs 'lib/**/*.ex' 'test/**/*.exs'
MIX_ENV=prod mix release
```

Requires Git, Linux, a C compiler and Python 3 for process fixtures. Tests create
real disposable repositories and use deterministic Elixir agents. They exercise
repair, bounded failure, reviewer tampering, exact-candidate approval, idempotency,
branch publication, direct-SDK gate bypass attempts and cancellation. Runtime tests
verify output/time bounds and cleanup of detached children on owner death.
A separate BEAM process is killed with SIGKILL after a mutation begins; recovery
must preserve the acknowledged attempt, suspend it and never invoke it again.
This verifies local log recovery, not power-loss/cluster-failover guarantees.

The legacy Erlang coding tests and CLI/TUI/MCP acceptance scripts were retired
with that implementation. Historical live-agent findings in `validation.md` are
not evidence for the replacement. Live provider qualification requires an
explicitly selected/configured agent and remains separate from these tests.

## SDK and dashboard

```sh
cd packages/loom_elixir
mix test
mix format --check-formatted
```

```sh
cd packages/loom_dashboard
mix test
cd ../../examples/dashboard_host
mix test
```

SDK tests cover native commands/builders, named/via supervision, event cursors,
acknowledgment/reconnect, revocation and instance lifecycle. Dashboard host tests
cover scoped LiveView access, filters, workflow/attempt/evidence rendering,
escaping, reconnect and compiled static assets.

From the repository root, isolated consumer/release checks use temporary local
Git snapshots; they never commit to the working repository:

```sh
python3 scripts/check_embedded_package.py
python3 scripts/check_dashboard_package.py
```

The SDK check builds path and pinned-Git consumers with the C compiler disabled,
removes the original source checkout and boots a Mnesia release twice. The dashboard
check builds a pinned-Git consumer, removes asset sources and serves compiled assets
from its release. Hex cache/network is required for dashboard dependencies. Both
checks verify that generic releases exclude Loom Code.

For browser UI changes, also use `scripts/check_dashboard_browser.cjs` against the
running fixture host described in [its guide](../../examples/dashboard_host/README.md).
