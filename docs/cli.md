# Command-line use

The current repository ships an embedded SDK, shared HTTP service, JSON CLI and
stdio MCP adapter. The former
`loom` / `loom-code` escript client, node-cookie RPC interface, objective-intake
commands and standalone Rebar release are no longer shipped. Old command lines
such as `loom submit`, `loom projects` and `loom approve` are historical.

## Current entry points

| Task | Interface |
| --- | --- |
| Discover or call a platform API/tool | `python3 scripts/loom.py tools` and `python3 scripts/loom.py call TOOL arguments.json`; see [CLI/MCP tools](mcp.md). |
| Author, validate, test or deploy a workflow | [Authoring commands](authoring.md) through `scripts/loom_dev.py` or the CLI/MCP catalogue. |
| Run the browser demo | [Preview setup/start/status/stop](getting-started.md). |
| Submit, query or control workflows | `Loom.submit/3`, `Loom.get/3`, command builders and other [SDK APIs](../packages/loom_elixir/README.md) inside the host VM. |
| Submit coding work | `Loom.Code.submit/6` from a configured [coding host](coding-workflows.md). |
| Explore interactively | Start your configured host with `iex -S mix`, then call its SDK instance using authenticated host context. |
| Deploy a host | Build that host's Mix release and supply its runtime database configuration. |
| Run focused development checks | [Developer testing commands](internal/testing.md). |

For a self-contained command-line SDK walkthrough, run
`mix run ../../docs/examples/first_workflow.exs` from `packages/loom_elixir` after
fetching dependencies. It uses explicit disposable ETS and no external provider.

## Build a product-specific client

A host can wrap the SDK in its own CLI, HTTP API or job consumer. Resolve current
identity and scope on the server, accept bounded product input, retain command IDs
and map public receipts/errors to the client. Do not expose arbitrary operation
modules, database credentials or Erlang distribution credentials to users.
The [shared service](../packages/loom_server/README.md) supplies authenticated
HTTP/JSON and bounded event subscriptions. See [MCP integration](mcp.md) for
the tool interface over those public contracts.

## Workflow development commands

AF1 supplies `python3 scripts/loom_dev.py` (or `mix loom.dev` in
`packages/loom_authoring`) for discover/scaffold/validate/test/register/run/inspect
and canonical source diff. Start with [Authoring](authoring.md). It is a development
tool package; the historical standalone runtime executable remains removed.
