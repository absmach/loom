# Loom authoring development tools

Start with [Author a Loom workflow](../../docs/authoring.md).

This development-only Mix package depends on the public embedded SDK for local
fixture execution and the independent HTTP client for remote commands. It does not
belong in an application worker's runtime dependencies. `mix loom.dev` implements
scaffold/discover/schema/validate/test/register/run/inspect/diff; the repository's
`scripts/loom_dev.py` launcher works from any consumer directory and emits JSON.

Operation discovery, authorization and remote execution remain owned by the server
and engine. `test` runs trusted local Elixir code. Registration writes JSON only.

Run `mix test` for fresh-scaffold, validation repair, replay and version-conflict checks.

Batch 1 adds `package`, `promote`, `diagnose`, the `agentic` scaffold and custom
`--catalogue` inputs. The engine-independent `scripts/loom.py` CLI/MCP adapter exposes
these commands and all published service operations. See [MCP](../../docs/tools.md)
for installation, scoped host configuration and local-code execution boundaries.
