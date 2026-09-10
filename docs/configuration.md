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

## Workflow stages

These settings belong in `planner.project_options`.

| Setting | Default | Effect |
| --- | --- | --- |
| `repo_path` | unset | Target repository; required for managed worktrees |
| `worktrees_root` | sibling `.loom-worktrees` directory | Parent directory for task worktrees |
| `base_ref` | `HEAD` | Reference used to create task branches |
| `target_branch` | `main` | Integration branch |
| `scheduler_enabled` | `false` | Launch ready tasks when capacity is available |
| `worker_adapter` | `loom_adapter_opencode` | Coding agent implementation |
| `worker_options` | `#{}` | Agent command, model, and timeout |
| `repair_planner` | `false` | Optional automatic repair and bounded follow-up replanning |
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

Enable both validation and review for an automated workflow. Disabling their
coordinators does not skip those task states: work can remain in `validating` or
`reviewing` without a coordinator to advance it.

Validation commands use an executable and argument list. Shell syntax requires an
explicit shell, for example `command => "sh", args => ["-c", "make test && make lint"]`.

The objective's autonomy level controls merge approval. `supervised` is the default
and waits for an operator; `trusted` merges eligible tasks automatically. See
[Core concepts](concepts.md#validation-review-and-merge).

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

Claude uses read-only MCP when configured; otherwise native tools and ambient MCP
servers are disabled. Ollama supports the same protocol with repository overview
only, using `loom_planner_adapter_ollama`, and rejects MCP settings. Custom planner
adapters implement the optional `replan/2` callback. These limits and history are
in-memory, consistent with the current workflow; durable restart reconciliation
and independent objective-level acceptance remain future work.

## Capacity and budgets

The top-level `capacity` map defaults to four workers and unlimited budgets.
`max_workers` limits concurrent executions across all projects. Requests are ordered
by priority within a project and shared round-robin across projects.

`global_budget` and `project_budgets` limit costs reported to Loom. They are not a
provider billing cap: coding CLI token and cost reporting is not consistently
normalized. Use provider controls when you need a hard spending limit.

## Notifications and shared context

The default notification adapter writes completion and escalation notifications to
the Loom log. Select a notification adapter through the top-level `notification` map.

For worker access to shared findings and operator questions, enable the optional
[MCP connection](mcp.md#enable-mcp). Agent and model settings are documented in
[Coding agents](agents.md).
