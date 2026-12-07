# CLI and MCP tools

Use the JSON CLI for scripts, the stdio MCP interface for agent clients, or the
Elixir SDK inside a host. The CLI and MCP adapter expose the same authorized
platform catalogue; neither runs a second workflow scheduler.

## Current entry points

| Task | Interface |
| --- | --- |
| Let an agent write, deploy and run workflows on a running server | The same endpoint with an operator token; see [deploy from an agent](durable-server.md#from-an-agent-or-a-script). |
| Let any MCP agent run your workflows as tools | `POST /v1/mcp` on the server; see [workflows as MCP tools](../packages/loom_server/README.md#workflows-as-mcp-tools). |
| Discover or call a platform API/tool | `python3 scripts/loom.py tools` and `python3 scripts/loom.py call TOOL arguments.json`; see [tool configuration](#host-configuration). |
| Author, validate, test or deploy a workflow | [Authoring commands](authoring.md) through `scripts/loom_dev.py` or the CLI/MCP catalogue. |
| Run a local server for workers, with virtual time | `mix loom.serve` in `packages/loom_server`; see [the local development server](getting-started.md#local-development-server). |
| Run the same workflows durably, on PostgreSQL | The `loom_service` image, or `mix loom.serve --durable`; see [run Loom for your workflows](durable-server.md). |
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
HTTP/JSON and bounded event subscriptions. See [MCP host configuration](#host-configuration) for
the tool interface over those public contracts.

## Workflow development commands

Use `python3 scripts/loom_dev.py` (or `mix loom.dev` in
`packages/loom_authoring`) for discover/scaffold/validate/test/register/run/inspect
and canonical source diff. Start with [Authoring](authoring.md). It is a development
tool package; the historical standalone runtime executable remains removed.

## CLI usage

Loom ships a stdio MCP adapter and a JSON CLI over the same catalogue:

```sh
python3 -m pip install -r scripts/requirements-authoring.txt
python3 scripts/loom.py tools
python3 scripts/loom.py tools loom_api_submit
python3 scripts/loom.py call loom_api_get arguments.json
python3 scripts/loom.py mcp
```

The adapter uses the published OpenAPI contract for every `loom_api_*` tool.
`loom_dev_*` tools wrap the documented development commands. Start with
[Author a Loom workflow](authoring.md), then retrieve the exact tool schema you need.
There is no tool-side scheduler or automatic retry. HTTP error bodies remain structured;
transport failure leaves mutation outcomes unknown. Preserve the original command
identity and reviewed revision when inspecting or replaying a request.

## Host configuration

Point an agent client's stdio MCP configuration at Python and the absolute
`scripts/loom.py` path with argument `mcp`. For clients accepting JSON configuration:

```json
{
  "mcpServers": {
    "loom": {
      "command": "python3",
      "args": ["/absolute/loom/scripts/loom.py", "mcp"],
      "env": {
        "LOOM_WORKSPACE": "/absolute/consumer",
        "LOOM_URL": "http://127.0.0.1:4117",
        "LOOM_TOKEN_FILE": "/private/scoped-loom-token"
      }
    }
  }
}
```

Use a Linux environment with Python 3.9+, the Python dependency and built Mix
development dependencies.
`LOOM_WORKSPACE` bounds local file arguments, including symlink resolution. It is
not an operating-system sandbox. `loom_dev_test` executes trusted Elixir source and
requires explicit `LOOM_ALLOW_LOCAL_CODE=1`; run untrusted authored code in a separate
sandbox without deployment or production credentials. For the legacy direct Mix CLI,
invoking `test` is itself the explicit local execution action.

`LOOM_TOOL_ALLOWLIST` optionally restricts discovery and execution to comma-separated
exact tool names. The default exposes the interface catalogue; server authorization
still controls execution. Configure a narrow list for a read-only or author-only agent.
The agent cannot supply URLs, tokens, policy files or arbitrary command flags as tool
arguments. HTTP API tools refuse non-loopback HTTP. Development tools retain the
independent Elixir client transport; configure HTTPS for remote hosts. Redirects and
automatic transport retries are disabled. Credentials are reread on every request for revocation/rotation.

Promotion reads the host-owned `LOOM_PROMOTION_POLICY_FILE`; it accepts no review or
registry override from tool arguments. Provision this in a separate trusted deployment
process when the author has shell/local-code access. See [reviewed artifact deployment](authoring.md#reviewed-artifact-deployment) for
artifact review, immutable registration, host activation and digest checks.

## Protocol and bounds

The newline-delimited JSON-RPC stdio transport follows the
[MCP transport specification](https://modelcontextprotocol.io/specification/2025-11-25/basic/transports).
It negotiates versions 2025-11-25, 2025-06-18, 2025-03-26 and 2024-11-05, then requires
the initialized notification before tool use. It provides initialize, ping,
tools/list (five tools per cursor page), and tools/call. It advertises no resources,
prompts, sampling, task or HTTP transport capabilities.

Input frames, tool arguments and individual tool results are bounded to 256 KiB.
Development commands have a 60-second deadline; HTTP requests use 15 seconds.
Pagination is explicit. Oversized results require a narrower query or exact attempt
inspection; they do not imply a mutation was rejected. The adapter emits only JSON-RPC
on stdout. Notifications produce no response, and tool failures use `isError` with
structured evidence rather than pretending an execution completed.

## Retired interfaces

The old Erlang `loom` / `loom-code` escripts, TUI, node-cookie RPC and standalone
objective-intake service are retired. Use the CLI/MCP tools above, the dashboard,
or a host IEx session with the public SDK. Older command examples remain historical
records in [the archive](archive/README.md).
