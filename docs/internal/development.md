# Development

Loom is a rebar3 Erlang/OTP umbrella with no third-party rebar dependencies. Use
Linux with `/proc`, Erlang/OTP with the standard `json` module, rebar3, Git, a
POSIX-like shell, and a C compiler (`cc`, or set `CC`). Runtime process-tree tests
also use `setsid` from util-linux. A compile hook builds the small process guard
from `apps/loom_runtime/c_src/` into the application’s `priv/` directory; relx
includes it, so deployed releases do not need a compiler. There is no unguarded
execution fallback when the helper or Linux subreaping is unavailable.
External coding CLIs and model servers are needed only for live integration checks.

## Build and run

From the repository root:

```sh
rebar3 compile
rebar3 eunit
rebar3 escriptize
rebar3 release
```

Generated artifacts live under `_build/`; do not edit them. Follow
[Getting started](../getting-started.md) to run the release and connect the client.
[Configuration](../configuration.md) is the canonical application-options reference.

## Code organization

The [architecture guide](architecture.md#otp-applications) defines application ownership.
Each application uses normal rebar3 `src/`, optional `include/`, and `test/` directories.
Shared records live in [`loom_store.hrl`](../../apps/loom_store/include/loom_store.hrl);
include them with `-include_lib("loom_store/include/loom_store.hrl")`.

| Change | Main home |
| --- | --- |
| Domain state, scheduling, capacity, Git coordination, shared context | `apps/loom_core` |
| Store contract and records | `apps/loom_store` |
| Command execution | `apps/loom_runtime` |
| Agent or notification integration | `apps/loom_adapters` |
| Public API and top-level wiring | `apps/loom` |
| Terminal behavior and presentation | `apps/loom_tui` |
| Command parsing and RPC clients | `apps/loom_cli` |

## Conventions

- Give one component ownership of each state transition or repository mutation.
- Put external integrations behind behaviours and pass options as maps.
- Access domain state through `loom_api` from CLI/TUI code; keep presentation out of coordinators.
- Append events where the corresponding domain fact is owned.
- Preserve structured runtime and adapter results, including failure metadata.
- Add focused coverage in the owning application; use top-level tests for wiring.
- Keep persistence behind the store contract so ETS does not become an application API.

See [Adapters](adapters.md) before extending an integration, and [Testing](testing.md)
for checks appropriate to the change. Documentation placement and maintenance rules
are in the [internal index](README.md#keeping-documentation-useful).
