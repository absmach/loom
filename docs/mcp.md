# MCP integration

The current Loom packages do not ship an MCP server or the former `loom mcp`
command. Historical standalone planner-context, findings, questions and blocker
APIs are not current engine endpoints. Loom's implemented integration surface is
the in-process Erlang/Elixir SDK.

## Expose host-owned tools

If your product needs MCP, implement the transport in the host and map a small set
of authenticated tools to SDK operations. For example, a host might expose submit,
read-run, read-attempt and approved gate-decision tools. This is integration guidance,
not a shipped tool catalog or wire protocol.

For each call, resolve current actor/scope through the host, validate bounded input,
check product permissions and call the SDK with that trusted context. Preserve
command identities and revisions across ambiguous replies. Only return authorized
bounded evidence. Keep credentials, private operation options and opaque remote
references out of public results.

Approval tools must validate actual host approval evidence. Neither an agent's
request nor a string labeled `receipt` grants permission. Read-only inspection tools
must not silently resume, retry, approve, cancel or submit new work.

## Agent-side MCP configuration

Coding CLIs may support their own MCP connections. Their installation, credentials
and tool permissions belong to that provider and your host configuration; Loom does
not configure an MCP server for them automatically. Review those permissions along
with the [agent adapter](agents.md) and repository execution boundary.
