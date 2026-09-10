# CLI reference

Build the client with `rebar3 escriptize`. The executable is
`_build/default/bin/loom`; it connects to the running Loom node. See
[Getting started](getting-started.md) for the separate release-management command.

## Commands

```text
loom submit <objective.md>
loom projects
loom status <project-id>
loom approve <task-id>
loom tui
loom requests <project-id>
loom answer <request-id> <answer>
loom mcp
```

Run `_build/default/bin/loom --help` for usage. In the examples below, replace project,
task, and request IDs with values returned by your node.

### Submit an objective

```sh
_build/default/bin/loom submit objective.md
```

Parses the [objective document](getting-started.md#prepare-an-objective), invokes the
planner, and returns the generated project ID and task count. Invalid objective
sections are rejected before planning. Submission has no client-side timeout;
the planner's configured runtime timeout controls its external command.

### List and inspect projects

```sh
_build/default/bin/loom projects
_build/default/bin/loom status project-1
```

`projects` lists IDs, states, and requesters. `status` shows the project's state and
a compact task list. Use the [TUI](tui.md) for execution details, waiting reasons,
operator actions, and output.

### Approve a merge

```sh
LOOM_APPROVED_BY=alice _build/default/bin/loom approve project-1/task-id
```

Approves a pending supervised merge. The task must be waiting for approval, and its
dependencies must already be integrated. The operator label is recorded as audit
metadata; it is not an authenticated identity.

### Open the terminal UI

```sh
_build/default/bin/loom tui
```

Starts the interactive operations view. Without a usable terminal, it prints a
single overview snapshot. Cancellation, retry, and abandonment are available through
the [TUI](tui.md#keys).

### Resolve a clarification

```sh
_build/default/bin/loom requests project-1
LOOM_APPROVED_BY=alice _build/default/bin/loom answer request-id "Use the existing parser policy."
```

`requests` returns project questions and blockers as JSON. `answer` records an
operator resolution. Resolving all blocking requests can schedule a new worker
execution under the task's retry policy. See [MCP](mcp.md#answer-questions-and-blockers)
for the complete lifecycle.

### Serve an MCP connection

`loom mcp` is launched by the coding agent when the worker's [MCP option](mcp.md#enable-mcp)
is enabled. It reads protocol requests from stdin and writes protocol responses to
stdout until EOF. Loom supplies the execution token and node connection environment.
It is not an interactive operator command.

## Environment

| Variable | Default | Purpose |
| --- | --- | --- |
| `LOOM_NODE` | `loom@<short-hostname>` | Target Erlang node |
| `LOOM_COOKIE` | `loom_cookie` | Node connection credential |
| `LOOM_APPROVED_BY` | `USER`, then `unknown` | Operator label for approvals, answers, and TUI actions |
| `LOOM_MCP_TOKEN` | supplied by Loom | Execution scope for MCP; unused by ordinary operator commands |

For example:

```sh
LOOM_NODE=loom@buildbox LOOM_COOKIE=secret _build/default/bin/loom projects
```

Node connectivity assumes a trusted local environment. See
[connection troubleshooting](troubleshooting.md#cannot-connect-to-loom).

## Exit status

| Code | Meaning |
| --- | --- |
| `0` | Command completed successfully |
| `1` | Service, RPC, file, or domain operation failed |
| `2` | Invalid command-line usage |
