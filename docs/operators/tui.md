# Terminal UI

`loom tui` is Loom's single-user operations view. It is implemented by the separate `loom_tui` OTP
application but launched and connected by `loom_cli`:

```sh
_build/default/bin/loom tui
```

The TUI refreshes the current view every second through public Loom API/RPC calls. It never reads ETS or
private process state directly.

## Views

### Overview

The overview puts operational attention first and then shows:

- projects with status, progress, completed tasks, and active task counts;
- queued/running executions with adapter, attempt, location, and elapsed time;
- recent domain activity;
- capacity health and worker usage in the header.

Attention includes retry-exhausted escalations, failed tasks, and supervised merges awaiting approval.

### Project

The project view shows the objective, requester, autonomy level, progress, and an indented dependency
list. Each task includes its state and a plain-language reason when it is blocked, queued, denied,
escalated, failed, or awaiting integration.

### Task and execution

The task inspector shows:

- state, title, waiting reason, priority, worker, and retry attempt;
- branch, commit, execution ID, runtime, node/OS PID, and duration;
- actions currently allowed by the state machine;
- the bounded output tail of the latest execution.

## Keys

| Key | Context | Action |
| --- | --- | --- |
| `j`, `k` | overview/project | Move selection down/up |
| `g`, `G` | overview/project | Jump to first/last item |
| `Enter` | overview/project | Inspect selected project or task |
| `b` | project/task | Go back |
| `1` | any view | Return to overview |
| `r` | any view | Refresh immediately |
| `a` | task | Approve a pending supervised merge |
| `c` | task | Cancel a ready, queued, or running task |
| `t` | task | Retry an escalated task and reset its attempts |
| `x` | task | Abandon an escalated task as failed |
| `q`, `Ctrl-C` | any view | Quit |

Actions appear only when the public API reports that they are valid. Approval, cancellation, retry, and
abandon all require `y`/`Y` confirmation; `n`, Escape, or any unrelated key leaves the action unexecuted.

## Operator identity

Actions use `LOOM_APPROVED_BY`, then `USER`, then `unknown` as the operator label. Cancellation also
records the fixed reason `operator request from loom tui`. These values are audit metadata only.

## Terminal behavior

On a normal terminal, Loom uses the alternate screen, hides the cursor, enters non-canonical input mode,
and restores the terminal on exit. It adapts rendering to the current terminal dimensions and sanitizes
stored content before drawing it.

If terminal geometry or `TERM` is unavailable, the TUI returns a 100-by-40 one-shot snapshot. On a
restricted pseudo-terminal where `/dev/tty` cannot be configured, it falls back to cooked input; keys may
then require Enter.

## Scope

The TUI is not a multi-user console, settings editor, DAG editor, or general project-management UI. If a
browser or multi-user interface becomes necessary, it should consume the same public API/event model as
a separate frontend.
