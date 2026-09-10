# CLI reference

Build the client with `rebar3 escriptize`. The executable is
`_build/default/bin/loom`; it connects to the running Loom node. See
[Getting started](getting-started.md) for the separate release-management command.

## Commands

```text
loom submit <objective.md>
loom intakes
loom intake <intake-id>
loom intake-answer <intake-id> <round> <answer>
loom intake-cancel <intake-id>
loom projects
loom status <project-id>
loom acceptance <project-id>
loom acceptance-resolve <project-id> <round> <retry|abandon>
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

If the planner needs an operator decision, submission returns JSON with an
`intake_id`, `status: "awaiting_clarification"`, a `round`, and a question with its
reason. No project or tasks are created until a valid plan is available.

### Clarify an objective before execution

```sh
_build/default/bin/loom intakes
_build/default/bin/loom intake intake-1
LOOM_APPROVED_BY=alice _build/default/bin/loom intake-answer intake-1 1 "Keep the existing compatibility policy."
_build/default/bin/loom intake-cancel intake-1
```

These commands return JSON. Use the current round number from `intake`; the answer
is recorded with the operator label and resumes planning against fresh committed
repository context. The response reports another question, `submitted` with a
project ID, or a terminal `escalated`/`failed` state. Repeating the same answer and
actor for an already answered round returns the current intake without another
planner call. Conflicting repeats and stale rounds are rejected.

The original objective, constraints, requester, and autonomy level remain unchanged;
recorded answers are included as separate context. An answer cannot approve a merge.
The default limit is three clarification rounds. If the planner still needs a
decision after that, revise the objective and submit it again. Failed or interrupted
resumption is never automatically replayed. Inspect the intake and any referenced
project before resubmitting an interrupted request.

Cancellation applies to paused or escalated intakes. It does not stop an active
planning command or cancel an already submitted project. Pending intakes survive
a planner-process restart while the store remains alive; all intake records are
lost on a node/store restart with the current in-memory backend.

### List and inspect projects

```sh
_build/default/bin/loom projects
_build/default/bin/loom status project-1
```

`projects` lists IDs, states, and requesters. `status` shows the project's state and
a compact task list. Use the [TUI](tui.md) for execution details, waiting reasons,
operator actions, and output. A task in `waiting_for_repair` is queued for or receiving
a repair plan. The TUI supports cancellation and escalations; see
[automatic repair troubleshooting](troubleshooting.md#automatic-repair-is-waiting-or-escalated).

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

### Resolve objective acceptance

When [objective acceptance](configuration.md#objective-acceptance) is enabled,
`status` shows its state and round. Inspect the criterion reports, evidence references,
and assessment history as JSON:

```sh
_build/default/bin/loom acceptance project-1
_build/default/bin/loom acceptance-resolve project-1 1 retry
```

Retry is available after escalation and consumes another configured round. Use
`abandon` to fail the project, including during an active assessment. Both actions
require the current round number; stale commands cannot affect a later assessment.
An operator cannot force acceptance or bypass follow-up merge approval.

### Serve an MCP connection

`loom mcp` is launched by the agent when [worker or planning MCP](mcp.md)
is enabled. It reads protocol requests from stdin and writes protocol responses to
stdout until EOF. Loom supplies the scoped token and node connection environment.
It is not an interactive operator command.

## Environment

| Variable | Default | Purpose |
| --- | --- | --- |
| `LOOM_NODE` | `loom@<short-hostname>` | Target Erlang node |
| `LOOM_COOKIE` | `loom_cookie` | Node connection credential |
| `LOOM_APPROVED_BY` | `USER`, then `unknown` | Operator label for approvals, answers, and TUI actions |
| `LOOM_MCP_TOKEN` | supplied by Loom | Planning or execution scope for MCP; unused by ordinary operator commands |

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
