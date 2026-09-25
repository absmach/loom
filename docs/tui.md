# Terminal interface

The former standalone terminal UI is not included in the current embedded product.
The old `loom tui` command, key bindings and node-cookie connection instructions
do not apply to this checkout.

Use the [dashboard](dashboard.md) for run lists, dependency graphs, attempts,
approvals, activity, artifacts and supported recovery controls. Start its local
example with [Getting started](getting-started.md).

For terminal-based development, call the [Elixir SDK](embedding.md) from the host's
IEx session or build a product-specific [command-line interface](cli.md). Keep the
same scoped authorization, current revisions and receipt-replay rules as the web
host; a terminal client is another consumer, not a separate scheduler.
