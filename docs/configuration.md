# Configuration

Set application options in [`config/sys.config`](../config/sys.config) and node name
and cookie in [`config/vm.args`](../config/vm.args). Rebuild the release after editing
these files and restart it to apply changes. Existing projects retain their submitted
options; restarting the current in-memory store discards those projects.

The checked-in configuration starts an empty control plane. Planning uses Claude,
but task scheduling, validation, review, and merging are disabled until configured.

## Configure a repository workflow

The following example enables all stages, uses OpenCode for coding, and runs
`sh verify.sh` in each task's worktree. Replace the repository paths and verification
command with values for your project. Install and configure the selected
[coding agents](agents.md) before submitting an objective.

```erlang
[
 {loom, [
   {capacity, #{max_workers => 2,
                global_budget => infinity,
                project_budgets => #{}}},
   {notification, #{adapter => loom_notification_adapter_log,
                    adapter_options => #{}}},
   {planner, #{
     adapter => loom_planner_adapter_claude,
     adapter_options => #{command => "claude",
                          runtime_options => #{timeout_ms => 300000}},
     max_tasks => 20,
     worker_type => opencode,
     task_timeout => 1800000,
     max_attempts => 3,
     project_options => #{
       repo_path => "/absolute/path/to/target-repository",
       worktrees_root => "/absolute/path/to/.loom-worktrees",
       base_ref => "main",
       target_branch => "main",
       scheduler_enabled => true,
       worker_adapter => loom_adapter_opencode,
       worker_options => #{command => "opencode", timeout_ms => 1800000},
       validation_enabled => true,
       validation_commands => [#{name => "tests", command => "sh",
                                 args => ["verify.sh"], timeout_ms => 300000}],
       validation_options => #{fail_fast => true},
       review_enabled => true,
       review_adapter => loom_review_adapter_claude,
       review_options => #{command => "claude",
                           runtime_options => #{timeout_ms => 300000}},
       merge_enabled => true,
       merge_backend => loom_merge_git,
       rebase => true
     }
   }}
 ]},
 {loom_store, [{backend, loom_store_ets}]},
 {loom_runtime, [{backend, loom_runtime_local}]}
].
```

The repository must already exist, and its base reference and target branch must be
valid. Use absolute paths. Keep the target checkout clean so accepted branches can
be merged. Loom creates a separate branch and worktree for each task.

## Planning and execution limits

These settings are entries in the `planner` map unless otherwise noted.

| Setting | Default | Effect |
| --- | --- | --- |
| `adapter` | `loom_planner_adapter_claude` | Produces the initial task graph |
| `adapter_options` | `#{}` | Planner command, model, and runtime options |
| `max_tasks` | `100` | Maximum accepted tasks in a plan |
| `max_clarification_rounds` | `3` | Maximum operator-answer rounds per initial intake (1–10) |
| `max_intakes` | `100` | Maximum retained intake records in the store (1–1000) |
| `worker_type` | `opencode` | Default worker label on planned tasks |
| `task_timeout` | `1800000` | Timeout recorded on tasks, in milliseconds |
| `max_attempts` | `3` | Retry limit before escalation |
| `project_options` | `#{}` | Repository and workflow settings below |

Set `project_options.worker_options.timeout_ms` explicitly to bound the worker
process. The task's `task_timeout` metadata is not automatically forwarded as a
runtime timeout. Planner, worker, validation, and reviewer timeouts are independent.

Configured repositories supply planning with a committed file index and root project
instructions. For source inspection through read-only tools, enable
[planning MCP](mcp.md#enable-repository-aware-planning) in `planner.adapter_options`.
The planner's tool-call, returned-output, and time limits are independent of worker capacity.

Initial planning may return a clarification instead of a task graph. Use the
[intake commands](cli.md#clarify-an-objective-before-execution) to inspect and answer
it. Each answer resumes the original submission with its saved configuration and
fresh repository context. Intake retention includes completed, failed, and cancelled
records; reaching `max_intakes` rejects creation of another clarification record.
Planner runtime limits apply independently to each round. No model process runs
while an intake waits for an operator answer.

## Local command output and cleanup

The default `loom_runtime_local` backend requires Linux with `/proc` mounted.
It supervises command descendants, including detached sessions, and kills and
reaps remaining descendants when the command exits, times out, or its runtime
caller stops. Commands must not rely on leaving background services running.
One-shot commands receive EOF on stdin. Cleanup uses `SIGKILL`.

Each command captures and streams at most **1 MiB** of combined stdout/stderr by
default. Set `max_output_bytes` inside the relevant adapter's `runtime_options`
(or `validation_options.runtime_options`), for example:

```erlang
worker_options => #{timeout_ms => 1800000,
                    runtime_options => #{max_output_bytes => 4194304}}
```

The allowed range is 1 byte–16 MiB. Exceeding the limit kills the command tree and
returns an `output_limit` error, even if the command would otherwise exit zero.
The result retains the captured prefix and includes `output_bytes` (captured raw
bytes), `max_output_bytes`, and `output_truncated`. Execution inspectors still
retain their existing 256 KiB tail of that captured output. Invalid or incomplete
UTF-8 becomes replacement characters in the returned text.

Streaming uses one acknowledged chunk at a time. Custom `log_fun` callbacks
should return promptly: a blocked callback delays the Erlang result, although
the OS supervisor still enforces the timeout and cleans up on caller death.
Ordinary worker shutdown waits for cleanup; forced worker/VM death triggers
independent cleanup through control-pipe closure. These limits apply to local
commands, not HTTP response bodies from Ollama or custom runtime backends.
The runtime timeout defaults to `infinity`; finite values must be positive
milliseconds, at most 2147483647.

A forced worker death (an untrappable kill, including a supervisor shutdown that
escalates past its timeout) does not release that task's capacity slot right away:
the scheduler polls for the guard process to actually disappear first, so a new
task cannot be dispatched while the old one's descendants are still being killed
and reaped. See `capacity_reconcile_poll_ms` and `capacity_reconcile_timeout_ms`
below; exceeding the timeout releases the slot anyway and logs a
`capacity_reconcile_timeout` event.

## Workflow stages

These settings belong in `planner.project_options`.

| Setting | Default | Effect |
| --- | --- | --- |
| `repo_path` | unset | Target repository; required for managed worktrees |
| `worktrees_root` | sibling `.loom-worktrees` directory | Parent directory for task worktrees |
| `base_ref` | `HEAD` | Initial planning reference and default task baseline |
| `target_branch` | `main` | Integration branch |
| `scheduler_enabled` | `false` | Launch ready tasks when capacity is available |
| `worker_adapter` | `loom_adapter_opencode` | Coding agent implementation |
| `worker_options` | `#{}` | Agent command, model, and timeout |
| `repair_planner` | `false` | Optional automatic repair and bounded follow-up replanning |
| `acceptance_planner` | `false` | Independent objective assessment after all tasks integrate |
| `question_planner` | `false` | Optional bounded planner for blocking technical worker questions |
| `validation_enabled` | `false` | Run configured verification commands |
| `validation_commands` | `[]` | Commands executed in the task worktree |
| `validation_options` | `#{}` | Validation behavior, including `fail_fast` |
| `review_enabled` | `false` | Request a structured review after validation |
| `review_adapter` | `loom_review_adapter_claude` | Reviewer implementation |
| `review_options` | `#{}` | Reviewer command, model, and timeout |
| `merge_enabled` | `false` | Integrate accepted tasks into the target branch |
| `merge_backend` | `loom_merge_git` | Git integration implementation |
| `rebase` | `true` | Rebase the task branch before merging |
| `capacity_reconcile_poll_ms` | `25` | Poll interval while waiting for a forced-death task's OS cleanup |
| `capacity_reconcile_timeout_ms` | `5000` | Bound on that wait before releasing capacity anyway |

Enable both validation and review for an automated workflow. Disabling their
coordinators does not skip those task states: work can remain in `validating` or
`reviewing` without a coordinator to advance it.

With merging enabled, dependent tasks start from `target_branch` after their
predecessors integrate. Objective-acceptance follow-up roots instead use the exact
assessed revision; their descendants use the updated target after integration.

Validation commands use an executable and argument list. Shell syntax requires an
explicit shell, for example `command => "sh", args => ["-c", "make test && make lint"]`.

The objective's autonomy level controls merge approval. `supervised` is the default
and waits for an operator; `trusted` merges eligible tasks automatically. See
[Core concepts](concepts.md#validation-review-and-merge).

If a project's coordinators restart (a one_for_all restart triggered by any
coordinator crash, or — with a durable backend — a full node restart) while
the project is still active, each stored task resumes individually rather
than the whole project halting: most tasks resume exactly where they were, and
a task that was actively running when the restart hit resumes as `ready` if
its worktree is clean or escalates to `escalated_for_human_review` (with a
`task_restart_escalated` event recording why) if there's any uncommitted or
committed change on it Loom can't verify the outcome of. The project itself
goes back to `active`; a `project_restart_reconciled` event marks that this
happened. Nothing is silently replayed or discarded — an escalated task needs
the same operator attention as any other escalation.

An acceptance-enabled project resumes the same way, including one caught
mid-assessment: the assessor is read-only until its result is applied, so an
interrupted round leaves nothing uncertain beyond the per-task handling above
— the project resumes at status `evaluating` with its round and history
unchanged, and the restarted acceptance coordinator dispatches a fresh
assessor for that round automatically. The one remaining halt path, for any
project regardless of acceptance, is reconciliation itself failing to
proceed safely (a store error, not an individual task or round being
unsafe): the project stops with status `failed`, no task processes
recreated, and its (always-present) acceptance map recording
`status => interrupted` and `reason => project_restart_requires_reconciliation`
— inspect retained evidence and use `loom acceptance-resolve` once you've
resolved the cause.

## Planner clarification

To route blocking technical worker questions to a planner, set this map in
`planner.project_options`. It has its own adapter settings; it does not inherit the
initial planner's configuration.

```erlang
question_planner => #{
  adapter => loom_planner_adapter_claude,
  adapter_options => #{command => "claude",
    mcp => #{command => "/absolute/path/to/loom/_build/default/bin/loom",
             max_calls => 16, max_output_bytes => 65536}},
  max_questions => 10,
  timeout_ms => 60000
}
```

The defaults are ten attempts per project and 60 seconds per question. Limits must
be positive, at most 100 questions and 300000 milliseconds. There is one active
clarification per project and one attempt per question; failures and uncertainty
fall back to the operator. Worker retries remain independently bounded.
Clarification calls use separate capacity from coding workers, as initial planning
does. These counts and time limits are not provider billing caps.

Claude can use the same bounded read-only MCP tools as initial planning. Without
MCP it receives only the objective, task, question, and repository overview; native
tools and ambient MCP servers are disabled. `loom_planner_adapter_ollama` supports
overview-only clarification with its usual model options and rejects MCP settings.
Custom adapters can implement the optional `clarify/2` callback. Missing callbacks
or invalid responses defer the question to the operator.

## Automatic repair and replanning

Set `repair_planner` in `planner.project_options` to enable this feedback loop.
It has independent adapter configuration; it does not inherit the initial planner
or question planner settings. Leave it `false` to retain the existing retry behavior.

```erlang
repair_planner => #{
  adapter => loom_planner_adapter_claude,
  adapter_options => #{command => "claude",
    mcp => #{command => "/absolute/path/to/loom/_build/default/bin/loom",
             max_calls => 16, max_output_bytes => 65536}},
  max_replans => 3,
  max_added_tasks => 20,
  timeout_ms => 60000
}
```

Execution failures, failed validation, rejected reviews, and revision requests
enter `waiting_for_repair`. The planner receives the objective, task criteria,
recent execution/validation/review/repair history, shared findings and resolutions,
and committed repository evidence from the failed task's worktree HEAD. History
counts and truncation are explicit. Uncommitted files are not visible through
repository tools. A changed HEAD invalidates the response.

A repair decision supplies new instructions for the same task and optionally up to
ten follow-up tasks. Loom preserves the original task description, criteria,
worktree, execution history, and policy. It allocates new task IDs, validates the
combined DAG, and redirects the task's unstarted consumers to wait for the new
follow-ups. Existing running or completed consumers cannot be rewritten. Follow-ups
use the normal scheduler, repository preparation, validation, review, budget, and
merge approval paths. The planner cannot change autonomy or approve integration.
Plans requiring new prerequisites for the failed task must defer to the operator;
this protocol supports repairs and follow-ups, not arbitrary graph replacement.

Defaults are three planning attempts and twenty added tasks **per project**, with
60 seconds covering both capacity queueing and generation. Configuration maxima
are 20 attempts, 100 added tasks, and 300000 milliseconds; values must be positive.
The task's existing `max_attempts` independently limits worker executions. Added
tasks cannot reset the project's planning allowance. There is one repair job per
project, admitted through the shared capacity manager; reported planner costs count
against its budget. Unknown provider costs cannot enforce a monetary ceiling.

Malformed plans, unavailable repository evidence, missing adapter callbacks,
exhausted limits, budget denial, timeouts, or explicit planner deferral escalate to
the operator. Use the existing task cancellation, retry, and abandon actions.

Cancellation invalidates in-flight results. The TUI shows waiting and escalation
reasons. Task/status API responses also expose repair instructions, repair history,
added task IDs, and dependency changes.

Claude repair uses read-only MCP when configured; otherwise native tools and ambient
MCP servers are disabled. Ollama supports repair with repository overview only,
using `loom_planner_adapter_ollama`, and rejects MCP settings. Custom planner
adapters implement the optional `replan/2` callback. Repair limits and history remain
in memory; durable recovery and restart reconciliation are unfinished.

## Objective acceptance

Enable `acceptance_planner` in `planner.project_options` with `merge_enabled => true`
and `repo_path`. It uses its own adapter settings. With the default `false`, completion
continues to mean that the current task graph has finished and integrated.

```erlang
acceptance_planner => #{
  adapter => loom_planner_adapter_claude,
  adapter_options => #{command => "claude",
    mcp => #{command => "/absolute/path/to/loom/_build/default/bin/loom",
             max_calls => 16, max_output_bytes => 65536}},
  max_rounds => 3,
  max_added_tasks => 20,
  timeout_ms => 60000
}
```

After every task integrates, the project enters `evaluating`. The assessor checks
every original objective criterion against the integrated target revision, retained
validation/review evidence, and operator answers. Successful repository reads may
be cited as evidence. Missing criteria, invented evidence references, invalid
responses, and a changed target revision cannot produce acceptance.

An assessment can accept all criteria, add a bounded follow-up DAG for unmet
criteria, or escalate uncertainty to the operator. New work preserves the objective
and autonomy and passes through normal execution, validation, review, and merge
approval. Completion and its notification wait for an accepted assessment.
Evidence references and criterion coverage are checked mechanically; whether that
evidence proves a requirement remains model judgment. Historical validations do
not automatically establish that the final integrated tree passes those checks.

Defaults are three assessment rounds and twenty added tasks per project. Maxima
are 20 rounds, 100 added tasks, and 300000 milliseconds. The deadline includes
capacity queueing; reported costs use shared budget accounting. These allowances
are separate from automatic repair's limits. Retries consume assessment rounds.
Custom adapters implement the optional `assess/2` callback; an unavailable callback
escalates instead of accepting. Ollama objective assessment is not implemented.

Inspect criterion reports and revision history with `loom acceptance <project-id>`.
Use `loom acceptance-resolve <project-id> <round> retry` after resolving the cause,
or `abandon` to fail the project and stop an active assessment. Stale rounds are
rejected, and retry cannot exceed the configured round limit. The TUI exposes
these actions in the project view. There is no action to waive objective acceptance.
If a project service restarts while acceptance-enabled work is unfinished, the
project resumes at its current round with its history intact and a fresh
assessor dispatched automatically; it does not replay tasks or reset round
limits. See [Workflow stages](#workflow-stages) for the same guard applied to
every project, regardless of objective acceptance, and for the one remaining
halt path (reconciliation itself failing to proceed safely).

## Capacity and budgets

The top-level `capacity` map defaults to four workers and unlimited budgets.
`max_workers` limits concurrent executions across all projects. Requests are ordered
by priority within a project and shared round-robin across projects.

`global_budget` and `project_budgets` limit costs reported to Loom. They are not a
provider billing cap: coding CLI token and cost reporting is not consistently
normalized. Use provider controls when you need a hard spending limit.
Reported spend is durable: a full node restart (with a durable backend
configured) reconstructs it from the stored cost history rather than
resetting every project to a fresh budget. The limits themselves
(`max_workers`, `global_budget`, `project_budgets`) are always re-read from
this static configuration on every boot.

## Durable storage

The default `loom_store_ets` backend is in-memory only: restarting the node loses
all projects, tasks, and history. Set `{loom_store, [{backend, loom_store_mnesia}]}`
to persist state to disk with Mnesia instead — built into Erlang/OTP, no separate
service or third-party dependency required:

```erlang
{loom_store, [{backend, loom_store_mnesia}]},
{mnesia, [{dir, "/absolute/path/to/loom-data"}]}
```

Set `mnesia`'s own `dir` to an absolute path outside the release's versioned
`lib/` directory (upgrading the release must not orphan this data). Left unset,
Mnesia defaults to a `Mnesia.<nodename>` directory under the current working
directory, which is fine for development but not for a directory a release
manager might change between runs.

Paired with this backend, a full node restart now reconstructs a supervisor
for every project that still needed one — any non-terminal project, or a
`failed` project specifically left `interrupted` by an earlier restart — the
same way `loom_store_ets` already does within a single running node. Each
reconstructed project resumes its tasks individually, exactly as described
under [Workflow stages](#workflow-stages) above: safe tasks resume, an
uncertain one escalates, and only a reconciliation failure (not an individual
unsafe task) falls back to the older `failed`/`interrupted` outcome. It still
doesn't reconcile a live OS-level process — see
[Supervision](architecture.md#supervision) and
[Storage and state](architecture.md#storage-and-state) for the exact
boundary of what reconstruction does and does not cover.

## Notifications and shared context

The default notification adapter writes completion and escalation notifications to
the Loom log. Select a notification adapter through the top-level `notification` map.

For worker access to shared findings and operator questions, enable the optional
[MCP connection](mcp.md#enable-mcp). Agent and model settings are documented in
[Coding agents](agents.md).
