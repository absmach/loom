# Embedded Loom host

A small Elixir application consuming `loom_elixir` through a normal dependency.
It supervises two named Loom instances and runs the shared draft/review/approval
fixture. One run completes; the other is cancelled. A cursor subscription receives
only the selected instance/workflow's events. No model, Git workspace or coding
runtime executes.

```sh
mix test
LOOM_MNESIA_DIR=/tmp/loom-example mix run -e ':ok = EmbeddedHost.run()'
MIX_ENV=prod mix release
```

Tests use ephemeral ETS. Development and release execution default to Mnesia;
`LOOM_MNESIA_DIR` chooses its directory. Release configuration includes Mnesia in
load mode so instances can prepare the disk schema before starting it.

The application, operations and policy live in `lib/`. `EmbeddedHost.Policy` is a
demo grant/receipt checker. Your product must provide current authorization and
real receipt verification. See the [SDK guide](../../packages/loom_elixir/README.md)
for integration contracts and execution limitations.

The root `scripts/check_embedded_package.py` also runs this host from isolated path
and pinned Git dependencies, assembles a release and checks two Mnesia boots.
