# Loom CLI and MCP tools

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
process when the author has shell/local-code access. See the deployment guide for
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
