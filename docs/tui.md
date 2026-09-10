# Terminal UI

`loom tui` is Loom's single-user operations view:

```sh
_build/default/bin/loom tui
```

The TUI refreshes the current view every second.

## Views

### Overview

The overview puts operational attention first and then shows:

- projects with status, progress, completed tasks, and active task counts;
- queued/running executions with adapter, attempt, location, and elapsed time;
- recent domain activity;
- capacity health and worker usage in the header.

Attention includes objective acceptance, exhausted-retry and repair escalations, failed tasks, supervised merges awaiting approval,
and tasks waiting for context. Use the [clarification commands](cli.md#resolve-a-clarification)
to read and answer questions or blockers.

### Project

The project view shows the objective, requester, autonomy level, progress, and an indented dependency
list. Each task includes its state and a plain-language reason when it is blocked, queued, denied,
escalated, failed, or awaiting integration. `waiting_for_repair` means a repair plan
is queued or being generated. After a plan is applied, added follow-ups appear in
the dependency list; each retains its normal merge approval gate.
Objective acceptance displays its state, round, and reason. An acceptance escalation
in the overview opens this project view; `t` requests another assessment when its
round allowance permits, and `x` abandons an active or escalated assessment.
Use [the acceptance CLI](cli.md#resolve-objective-acceptance) for full criterion reports.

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
| `c` | task | Cancel a ready, queued, or running task, or one waiting for context or repair |
| `t` | task | Retry an escalated task and reset its attempts |
| `x` | task | Abandon an escalated task as failed |
| `t` | project | Retry escalated objective acceptance within its round limit |
| `x` | project | Abandon active or escalated objective acceptance |
| `q`, `Ctrl-C` | any view | Quit |

Retry resets the task attempt counter, but does not reset the project-wide repair
planning or added-task limits. Cancellation during repair discards late responses.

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
