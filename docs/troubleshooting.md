# Troubleshooting

Start with `loom status <project-id>` and the [TUI task inspector](tui.md) to find the
state, waiting reason, and latest execution output. The sections below separate
connection, agent, and workflow problems.

## Cannot connect to Loom

Check that the release is running:

```sh
_build/default/rel/loom/bin/loom ping
```

A failed ping usually means the node is stopped or the connection settings differ.
Start it with `foreground` as described in [Getting started](getting-started.md).
Check that `LOOM_NODE` and `LOOM_COOKIE` match the node name and cookie in
`config/vm.args`. The default node uses a short hostname; mixing short and fully
qualified names can prevent connection. Erlang distribution and EPMD must also be
reachable in your local environment.

The release manager and client are different executables: use
`_build/default/rel/loom/bin/loom` to start or stop the node, and
`_build/default/bin/loom` for project commands.

## Submission fails

Check the [required objective sections](getting-started.md#prepare-an-objective).
Loom rejects malformed objectives before invoking the planner, and rejects invalid
or cyclic task graphs returned by the planner.

If the planner executable is missing or unauthenticated, check its installation,
credentials, and the `PATH` inherited by the Loom release. The default planner uses
`claude`, even if you selected a different coding worker. Planner and reviewer
settings are independent of worker settings.

`repository_context_failed` means the configured repository revision could not be
read, its index exceeded the bound, or its reference changed while planning. Check
`repo_path` and `base_ref`; retry after concurrent Git changes settle. Context reads
committed files, so untracked and uncommitted content will not appear.

For planning MCP failures, check the absolute client path, repository configuration,
and session limits. Complete argument overrides are rejected. Exhausted call/output
budgets and expired sessions are reported explicitly; see
[planning MCP](mcp.md#enable-repository-aware-planning) for limits and pagination.

## Local command failures

- `output_limit`: the command exceeded its combined stdout/stderr allowance.
  Reduce verbose output or raise `runtime_options.max_output_bytes` within the
  [documented bound](configuration.md#local-command-output-and-cleanup). The retained
  prefix is diagnostic evidence; the execution is failed, not successful truncated output.
- `invalid_runtime_limits`: use a positive output limit up to 16 MiB and a positive
  finite timeout up to 2147483647 ms, or `infinity` for the timeout.
- `process_guard_unavailable` / `process_guard_start_failed`: rebuild with a C
  compiler and check that the release contains executable
  `lib/loom_runtime-*/priv/loom_process_guard`.
- `process_guard_failed`: check that the host is Linux with readable `/proc` and
  permits child subreaping. The backend does not fall back to an unguarded command.

A command's background children are stopped when it finishes. Start persistent
services outside the task command if they must outlive it.

## Agents and local models

Authentication can succeed while coding tools remain blocked. Look for denied
commands or approval prompts in the execution output, then configure the selected
agent's [headless permissions](agents.md#headless-tool-permissions) for the assigned
repository. Antigravity edit permission, in particular, does not grant shell access.
Git worktrees may refer to repository metadata outside the worktree directory, which
must also be accessible to the agent.

If a worker exits successfully without useful changes, inspect the actual tool
results and repository state. An agent's final text or zero exit status does not
prove that it edited, verified, or committed the task. Keep validation and review
enabled to check the result.

For OpenCode with local inference:

- Confirm that the selected provider/model works with OpenCode's native tools, not
  just chat. Tool-like text is not an executed tool call.
- Check the provider's model capabilities, tool template, and tool-call parser when
  calls are missing or malformed. Those settings belong to OpenCode and its provider.
- Check effective context and output limits. Truncated calls or output spent entirely
  on reasoning can prevent useful commands.
- If the inference server refuses to load the model, check currently available
  memory, context size, and concurrency. Total installed RAM and model file size
  alone do not describe the memory available for that request.
- Set `worker_options.timeout_ms` explicitly. Increasing a timeout helps a slow
  working model; it does not repair malformed calls or denied tools.

Changing models does not require a new Loom adapter. See [Coding agents](agents.md).

## Tasks remain ready or queued

Check `scheduler_enabled`, active worker capacity, and reported budget limits in
[Configuration](configuration.md). A ready task may be queued for a worker slot.
Dependent tasks wait for predecessors; when merging is enabled, they wait for those
predecessors to be integrated into the target branch.

## Tasks remain validating or reviewing

The state machine still enters these states when their coordinators are disabled.
Enable both `validation_enabled` and `review_enabled` for a complete workflow.
Configuration is captured when a project starts; editing the file does not update
that running project.

Validation runs in the task worktree. Check executable paths, arguments, dependencies,
and the command timeout. Shell operators such as `&&` require an explicit shell.
For review failures, inspect reviewer authentication, output, and retry limits.

## Automatic repair is waiting or escalated

Repair is opt-in through `planner.project_options.repair_planner`; its adapter and
options are independent of initial planning, worker, and review settings. Without
it, existing failure/retry behavior applies. See
[repair configuration](configuration.md#automatic-repair-and-replanning).

A task in `waiting_for_repair` may be queued for shared capacity or waiting for the
planner. The deadline covers both. Inspect the TUI's waiting reason and latest
failure; cancelling the task prevents a late response from resuming it.

For escalations, the reported reason identifies the next check:

| Reason | Check |
| --- | --- |
| `invalid_repair_plan` | The adapter must return the repair schema; follow-up IDs must be unique, with acyclic dependencies only on other returned follow-ups. |
| `repair_planning_failed` | Check repository access, planner authentication/configuration, and whether a custom adapter implements `replan/2`. |
| `repository_changed_during_planning` | The failed worktree's HEAD changed while the planner inspected it. Settle concurrent changes before retrying. |
| `repair_timeout` / `repair_planner_stopped` | Check queue pressure, planner/runtime availability, and the configured deadline. |
| `budget_exhausted` / `capacity_unavailable` | Check the shared capacity service and reported-cost limits. Queued requests recheck budgets before launch. |
| `repair_round_limit` / `repair_task_limit` | The project's planning-attempt or added-task allowance is exhausted. A task retry does not reset these limits. |
| `retry_policy_exhausted` | The task reached its worker-attempt bound. |
| `dependent_already_started` | A consumer is already running or has history; the repair cannot rewrite it. |

A planner may also defer with a written reason when it lacks evidence or needs an
operator decision. The protocol repairs the original task and inserts follow-ups;
new prerequisites for that task or arbitrary graph replacement require operator
intervention. Original task criteria, worktrees, and histories are preserved.
Use the existing TUI retry or abandon action after assessing the failure. Retry
starts another execution; it does not change a running project's configuration or
approve any merge. Repository tools inspect committed files, not uncommitted edits.

## Merge is waiting or failing

A supervised objective waits for operator approval after validation and review.
Use `loom approve <task-id>` or the TUI's approve action. Dependencies must already
be integrated before approval can proceed.

For failed integration, check that the worker created the expected commit, the
configured target branch exists, and the target checkout is clean. Resolve repository
problems before retrying; Loom aborts unsuccessful rebase or merge operations.

## Tasks completed but the objective is unfinished

With [objective acceptance](configuration.md#objective-acceptance) enabled, completing
and integrating every current task starts an independent assessment. A project in
`evaluating` may be queued for shared capacity or waiting for the assessor. Inspect
its current round, criterion reports, evidence references, and reason:

```sh
_build/default/bin/loom acceptance project-1
```

An assessment can return the project to `active` with follow-up tasks for missing
criteria. Those tasks still need validation, review, and their own supervised approval.
Uncertainty or failure puts the project in `escalated_for_human_review`.

| Reason | Check |
| --- | --- |
| `invalid_acceptance_configuration` | Enable merging, set `repo_path`, and use positive limits within the documented maxima. |
| `invalid_acceptance_result` | The assessor must cover every original criterion and cite supplied evidence or successful MCP file reads; inspect the response and adapter contract. |
| `acceptance_planning_failed` / `acceptance_planner_stopped` | Check repository access, authentication, adapter configuration, and the optional `assess/2` callback. Ollama does not implement objective assessment. |
| `repository_changed_during_planning` | The integrated target changed during assessment; settle concurrent Git changes before retrying. |
| `acceptance_timeout` / `budget_exhausted` / `capacity_unavailable` | Check shared capacity, reported-cost budgets, and the deadline, which includes queueing. |
| `acceptance_round_limit` / `acceptance_task_limit` | The assessment or added-task allowance is exhausted; retry does not reset either limit. |
| `acceptance_evidence_too_large` | The original objective, answers, and retained evidence exceed the package bound; Loom escalates rather than silently dropping constraints. |

After resolving a recoverable cause, use the current round number from `acceptance`:

```sh
_build/default/bin/loom acceptance-resolve project-1 1 retry
```

Retry consumes another assessment round and is available only after escalation.
`abandon` fails the project and also stops an active assessment. A
`stale_acceptance_round` error means the command no longer applies; inspect the
current state. The TUI project view exposes the same permitted actions. No action
waives acceptance or approves follow-up merges automatically.

If a project's coordinators restart (same-node, or a full node restart with a
durable backend configured), the project resumes — acceptance-enabled or
not: each stored task is checked individually and either resumes at its own
status or, only for a task that was actively running, escalates to
`escalated_for_human_review` if its worktree has any uncommitted or committed
change Loom can't verify the outcome of (or the worktree itself is
missing — it fails closed, not open). Look for a `task_restart_escalated`
event on that task for the reason, and resolve it the same way as any other
escalation. The project's own status (`active`, `evaluating`, or
`escalated_for_human_review`) is left as found, so an in-flight objective
acceptance round resumes too: its assessor is read-only until a result is
applied, so nothing was left uncertain by the restart, and a fresh assessor
for that same round gets dispatched automatically.

The one remaining halt path, for any project, is reconciliation itself
failing to proceed safely (a store error, not any individual task or round
being unsafe): the project becomes `failed` with acceptance status
`interrupted` and reason `project_restart_requires_reconciliation`. In that
case, stored task records and history remain visible but task actions are
disabled; inspect retained evidence and Git state before submitting new
work. A full node/store restart without a durable backend configured still
loses everything.

## MCP and clarifications

If no Loom tools appear, check that the worker is OpenCode or Claude, `mcp.command`
is the absolute path to the built escript, and `timeout_ms` is positive and no more
than one hour. Remove complete `args` overrides and conflicting injected `loom`
server entries. Existing agent policy can still prevent a tool call after discovery.
See [MCP setup](mcp.md#enable-mcp).

An `unauthorized`, `expired_scope`, or `stale_execution` result can mean the execution
has ended, timed out, or lost its scope after a context-service restart. Do not copy
an old worker's token into a new session. The bridge connects to the existing node
through stdio and Erlang RPC, not an HTTP MCP URL.

For `waiting_for_context`, list requests with `loom requests <project-id>` and resolve
them with `loom answer <request-id> "answer"`. All blocking requests must be answered.
Resumption creates a new execution and consumes retry policy; exhausted attempts
require the TUI's escalation action. Answering a question does not approve a merge.

Finding applicability is checked against the consumer's captured committed baseline.
`stale` means the source is not its ancestor or the repository tree changed;
`unknown` means the required Git evidence could not be verified within its bounds.
Inspect the supplied reason and revisions, then recheck the claim against current
code before relying on it. Even `verified` establishes revision compatibility only,
not the truth of the finding. See [MCP finding evidence](mcp.md#worker-tools).

## Terminal display problems

Run `loom tui` in a terminal with a valid `TERM` and terminal dimensions. Redirected
output or unavailable terminal geometry produces a single snapshot. In a restricted
pseudo-terminal, keys may require Enter.

If a forced termination leaves the terminal in an unusual state, use your terminal's
reset command or `reset` in the shell, then restart the client.

## Projects disappeared after restart

The current ETS store is in memory. Stopping the node loses project, task, execution,
and context history. Existing files and Git commits do not reconstruct the project.
There is no supported durable recovery procedure yet.
