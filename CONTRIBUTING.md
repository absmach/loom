# Contributing to Loom

Start with the [developer guide](docs/internal/development.md) for setup, package
ownership and a normal change workflow. Read the [architecture](docs/internal/architecture.md)
before changing execution or storage, and select the smallest relevant checks from
[Testing](docs/internal/testing.md).

Loom's generic engine stays in Erlang. Elixir SDK, dashboard and coding-product
behavior live in their packages. Product code consumes the public SDK; it does not
introduce a second scheduler or private workflow database. PostgreSQL is the only
durable store. Explicit ETS fixtures remain useful for fast unit tests.

For a contribution, describe the concrete behavior change, explain compatibility
or recovery implications, include focused evidence and update the affected usage
reference. Do not change unrelated files, regenerate assets without a source change,
include credentials, or claim a test profile that was not run. Ordinary changes do
not require the full qualification matrix or live model calls.
