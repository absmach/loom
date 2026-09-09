# CLI reference

The client executable is created by `rebar3 escriptize` at `_build/default/bin/loom`. Operator commands
talk to the running Loom node over distributed Erlang RPC. `loom mcp` remains connected for an agent's
stdio session; the TUI remains connected while interactive.

## Commands

```text
loom submit <objective.md>
loom status <project-id>
loom approve <task-id>
loom projects
loom tui
loom requests <project-id>
loom answer <request-id> <answer>
loom mcp
```

Use `_build/default/bin/loom --help` to print the same list.

### `submit`

Reads and parses an objective Markdown file, invokes the configured planner, creates the project
supervision tree, and returns its generated ID and task count.

```sh
_build/default/bin/loom submit objective.md
```

Submission has no client-side timeout because planning can take longer than an ordinary status query.
Invalid or incomplete objective sections are rejected before the planner runs.

See the repository's [toy objective](../../test/fixtures/toy_objective.md) for a complete example.

### `projects`

Lists project ID, state, and requester:

```sh
_build/default/bin/loom projects
```

### `status`

Shows the project state and a compact list of task IDs, states, and titles:

```sh
_build/default/bin/loom status project-1
```

Use the TUI for execution details, waiting reasons, attention items, and logs.

### `approve`

Approves a supervised merge candidate:

```sh
LOOM_APPROVED_BY=alice _build/default/bin/loom approve project-1/task-id
```

The identity comes from `LOOM_APPROVED_BY`, then `USER`, then `unknown`. It is stored as audit metadata
but is not authenticated. Approval fails unless that task is currently waiting for merge approval and
its dependencies have already been merged.

### `tui`

Starts the interactive terminal interface:

```sh
_build/default/bin/loom tui
```

When stdin/stdout do not expose a usable terminal, the command prints a one-shot overview instead. See
the [TUI guide](tui.md).

## Connection environment

### Clarification commands

`loom requests <project-id>` returns the project's questions and blockers as JSON, including their
status, originating execution and answer. `loom answer <request-id> "answer"` records an operator
resolution. Actor identity follows `LOOM_APPROVED_BY`/`USER`. This is not merge approval: the task still
passes validation, review and its integration gate. Resolved blocking requests can schedule a new
worker execution under retry policy. See [MCP clarification lifecycle](../design/mcp-servers.md#questions-blockers-and-resumption).

### MCP stdio command

`loom mcp` is launched by an enabled worker's agent client. It requires `LOOM_MCP_TOKEN`, `LOOM_NODE`
and the node cookie supplied by Loom's launcher. It reads MCP requests from stdin and emits only JSON
protocol responses to stdout until EOF. Do not copy a previous execution's environment to create a new
session; scopes expire and are revoked. See [MCP setup](../design/mcp-servers.md#enable-a-worker-connection).

### Environment reference

| Variable | Default | Purpose |
| --- | --- | --- |
| `LOOM_NODE` | `loom@<short-hostname>` | Target distributed Erlang node |
| `LOOM_COOKIE` | `loom_cookie` | Distribution cookie used by the client |
| `LOOM_APPROVED_BY` | `USER`, then `unknown` | Operator label for approvals and TUI actions |
| `LOOM_MCP_TOKEN` | supplied by worker launcher | Short-lived scope for MCP calls; not used by ordinary operator commands |

Example:

```sh
LOOM_NODE=loom@buildbox LOOM_COOKIE=secret _build/default/bin/loom projects
```

## Exit behavior

- `0`: command completed successfully;
- `1`: service, RPC, file, or domain operation failed;
- `2`: invalid command-line usage.

The CLI intentionally exposes only stable user commands. Cancellation and escalation resolution are
currently TUI actions, though they use the same public `loom_api` boundary.
