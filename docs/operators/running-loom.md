# Running Loom

This guide covers the current single-node, single-user release. Loom is not hardened for an untrusted
network and its ETS state is ephemeral.

## Build the release and client

```sh
rebar3 escriptize
rebar3 release
```

The release manager is `_build/default/rel/loom/bin/loom`; the user client is
`_build/default/bin/loom`.

## Start and stop

For local development:

```sh
_build/default/rel/loom/bin/loom foreground
```

Useful release commands include:

```sh
_build/default/rel/loom/bin/loom ping
_build/default/rel/loom/bin/loom remote_console
_build/default/rel/loom/bin/loom stop
```

`daemon` is also available from the generated release script, but foreground mode gives clearer logs
during development.

## Configuration

Release configuration lives in `config/sys.config`; node name and cookie live in `config/vm.args`.
Rebuild and restart the release after changing them.

The checked-in configuration intentionally contains only `{loom, []}`. Code defaults therefore start:

- capacity with four worker slots and unlimited budgets;
- the log notification adapter;
- the Claude planner adapter;
- ETS storage and the local process runtime.

Task scheduling, validation, review, and merging are false by default. The current state machine does not
skip validation or review automatically, so an automated coding workflow should enable both stages.

The following example shows the shape of a complete local configuration. Replace paths and validation
commands for the target repository:

```erlang
[
  {loom, [
    {capacity, #{
      max_workers => 2,
      global_budget => infinity,
      project_budgets => #{}
    }},
    {notification, #{
      adapter => loom_notification_adapter_log,
      adapter_options => #{}
    }},
    {planner, #{
      adapter => loom_planner_adapter_claude,
      adapter_options => #{
        command => "claude",
        runtime_options => #{timeout_ms => 300000}
      },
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
        worker_options => #{
          command => "opencode",
          timeout_ms => 1800000,
          runtime_options => #{}
        },

        validation_enabled => true,
        validation_commands => [
          #{
            name => "tests",
            command => "sh",
            args => ["verify.sh"],
            timeout_ms => 300000
          }
        ],
        validation_options => #{fail_fast => true},

        review_enabled => true,
        review_adapter => loom_review_adapter_claude,
        review_options => #{
          command => "claude",
          runtime_options => #{timeout_ms => 300000}
        },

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

Use absolute repository and worktree paths. The target repository must be a Git repository, the base and
target references must exist, and its main checkout must be clean when Loom merges.

## Important options

| Option | Default | Meaning |
| --- | --- | --- |
| `capacity.max_workers` | `4` | Maximum concurrent worker executions |
| `capacity.global_budget` | `infinity` | Deny new work after reported total cost reaches this value |
| `capacity.project_budgets` | `#{}` | Map of project ID to budget |
| `planner.adapter` | `loom_planner_adapter_claude` | Objective-to-task-graph adapter |
| `planner.max_tasks` | `100` | Maximum accepted tasks in one plan |
| `planner.task_timeout` | `1800000` | Timeout stored on each task; not yet forwarded automatically |
| `planner.max_attempts` | `3` | Failed validation/review attempts before escalation |
| `project_options.repo_path` | unset | Target Git checkout; unset means no worktree is created |
| `project_options.worktrees_root` | sibling `.loom-worktrees` | Root for task worktrees |
| `project_options.base_ref` | `HEAD` | Commit/reference from which task worktrees start |
| `project_options.target_branch` | `main` | Integration branch |
| `project_options.scheduler_enabled` | `false` | Request capacity and run ready tasks |
| `project_options.validation_enabled` | `false` | Run configured validation commands |
| `project_options.review_enabled` | `false` | Invoke the review adapter |
| `project_options.merge_enabled` | `false` | Gate dependencies on integration and merge candidates |
| `project_options.rebase` | `true` | Rebase a task branch before merge |

Adapter `runtime_options` may contain `cwd`, `timeout_ms`, and `env`. The scheduler supplies each worker's
worktree and execution ID automatically. Set `worker_options.timeout_ms` to enforce a worker timeout in
the current implementation.

## Submit and monitor

```sh
_build/default/bin/loom submit objective.md
_build/default/bin/loom projects
_build/default/bin/loom status project-1
_build/default/bin/loom tui
```

For supervised projects, approve an eligible merge from the TUI or CLI:

```sh
LOOM_APPROVED_BY=alice _build/default/bin/loom approve project-1/task-id
```

The identity is audit metadata, not an authenticated principal.

## Operational limitations

- Stopping the VM destroys ETS records and events.
- Project supervision trees are not reconstructed after a restart.
- Execution is local; there is no container or remote worker isolation yet.
- Output retained in ETS is bounded, but there is no external log store.
- The distributed Erlang endpoint and cookie assume a trusted machine/network.
- There is no config reload; restart after changes.

See [Troubleshooting](troubleshooting.md) for common failure modes.
