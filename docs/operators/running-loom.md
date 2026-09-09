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

### Coding bot selection

Select one worker adapter per project through `planner.project_options.worker_adapter` and set
`planner.worker_type` to the matching label for task metadata. The model used by the worker is independent
of the planner/reviewer model.

| Coding bot | Worker adapter | Executable / unattended mode | Model option |
| --- | --- | --- | --- |
| OpenCode | `loom_adapter_opencode` | `opencode run` | `model => "provider/model"` |
| Claude Code | `loom_adapter_claude` | `claude -p` | `model => "sonnet"`, or an available model ID |
| Codex | `loom_adapter_codex` | `codex exec --sandbox workspace-write` | `model => "available-model-id"` |
| Antigravity CLI | `loom_adapter_antigravity` | `agy -p` (the CLI, not the desktop launcher) | `model => "available-model-slug"` |
| Mistral Vibe | `loom_adapter_mistral` | `vibe -p --trust` | `model` sets `VIBE_ACTIVE_MODEL` to a configured alias |

For example, cloud-backed Claude Code coding for the toy fixture uses:

```erlang
worker_adapter => loom_adapter_claude,
worker_options => #{
  model => "sonnet",
  extra_args => ["--allowedTools", "Bash(git *)", "Bash(sh verify.sh)"],
  timeout_ms => 300000
}
```

Claude Code, Codex, Antigravity and Mistral Vibe have passed the full toy workflow with cloud models.
OpenCode/Ollama remains opt-in: a connectivity probe passed, but the bounded Phi-4 coding retest still
failed after native tool execution. No local model is selected or downloaded by default. Qwen is
excluded from this test setup. The [integration guide](../development/agent-integrations.md) describes
the exact worker contracts, test profile and limitations.

All five adapters use the same task instructions and preserve worktree, branch, execution ID, timeout,
output and failure metadata. `extra_args` adds CLI options while retaining the generated task prompt.
`command` overrides the executable; `args` replaces the entire argument list, including the prompt.
Model metadata records the requested selection; it does not independently verify which model a wrapper ran.
Provider-specific token/cost accounting is not yet extracted from coding CLI output; raw output remains
available for inspection. Loom's reported-cost budget accounting cannot substitute for provider-side
spending limits when a worker does not report cost.

Each CLI must already be installed and configured for its provider. No adapter silently bypasses all
tool permissions. Claude defaults to `acceptEdits`; allow the task's verification/commit commands with
scoped `--allowedTools` entries in `extra_args`. Antigravity shell commands need allow rules in its CLI
settings. Vibe uses the configured agent's tool policy; select an appropriate agent with `extra_args`.
Codex uses its own workspace sandbox and may require additional writable directories for Git worktree
metadata. Protected Git writes can still require approval: the acceptance runner also sets
`--approve-for-me` on the installed Codex CLI to route those requests through automatic review. This
flag is a runner choice, not an adapter default. These policies are separate from Loom's supervised
merge approval.

For the Antigravity toy acceptance test, the following entries were temporarily configured in
`~/.gemini/antigravity-cli/settings.json` (merge them into any existing permission rules):

```json
{
  "permissions": {
    "allow": ["command(git)", "command(sh verify.sh)"]
  }
}
```

`--mode accept-edits` approves file edits; shell commands still need their own permission rules in
headless mode. These entries apply to other CLI sessions while installed. They allow Git commands and the
fixture's verification command, without enabling all shell commands. The acceptance runner consumes
the existing settings and does not modify them.
Both test entries were removed afterward and the original settings restored; future unattended runs
must configure the command permissions they require.
The adapter registers the assigned worktree before additional directories and supplies its path and
branch in the task prompt. It tells the agent to inspect/edit with native file tools and run Git and
verification commands separately, so an otherwise permitted command is not denied because it also
chains an unapproved command such as `ls`.

Antigravity and other agents can finish a response without completing denied actions. Process exit zero
is therefore not proof of task completion: keep validation, review and commit checks enabled. Structured
Claude, Codex, Antigravity and OpenCode error output is also recognized by the worker adapters.
Antigravity `denied_actions` and Mistral Vibe approval-denial callbacks are treated as failures.

The adapter contracts are tested with deterministic runtimes. Live acceptance runs are separate
checks; each verifies only the selected providers and configuration. Claude Code, Codex, Antigravity and
Mistral Vibe passed the toy workflow. Antigravity's pass used the temporary command rules above. See the
[acceptance report](../development/live-acceptance-2026-09-09.md).

CLI references: [Claude Code](https://code.claude.com/docs/en/headless),
[Codex](https://learn.chatgpt.com/docs/non-interactive-mode),
[Antigravity](https://antigravity.google/docs/cli/headless/),
[Mistral Vibe](https://github.com/mistralai/mistral-vibe),
[OpenCode](https://opencode.ai/docs/cli/).

### Local planning and review

Use `loom_planner_adapter_ollama` and `loom_review_adapter_ollama` to run these two stages locally too.
They call Ollama's structured generation API through OTP `httpc`; graph and review validation still run
inside Loom. They perform one generation each and do not implement repository investigation or replanning.

Both accept:

```erlang
#{model => "explicitly-selected-model", base_url => "http://127.0.0.1:11434",
  context_length => 8192, max_tokens => 2048, timeout_ms => 300000, keep_alive => 0}
```

The `model` option is required; omitted or empty models return `ollama_model_required` before any
request. Other values above are defaults. Use an HTTP endpoint for the local Ollama server. A truncated generation, missing
model, malformed response or connection failure is returned as an error. `keep_alive => 0` requests
unloading after generation. Worker model context is configured separately in OpenCode/Ollama.

### MCP server availability

OpenCode and Claude workers support an opt-in local MCP connection. In their `worker_options`, set
`mcp => #{command => "/absolute/path/to/_build/default/bin/loom"}` and an explicit `timeout_ms` of at
most one hour. The launcher injects per-execution environment/configuration and revokes scope afterward;
no global settings are changed. The server is the `loom mcp` stdio bridge, not an HTTP listener.

Use `loom requests <project-id>` to list clarification requests and
`loom answer <request-id> "answer"` to resolve one. Successful worker results with pending blocking
requests enter `waiting_for_context`; after resolution a new execution resumes under the retry policy.
Requests and findings are shared through ETS and do not survive a VM restart.

See [MCP servers and agent communication](../design/mcp-servers.md) for the tools, schemas, permission
scope, trust boundary, lifecycle and acceptance evidence. Default Claude planning/review still disables
tools, and Ollama adapters still perform direct generation; planner-side MCP remains future work.

### Workflow options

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

The local runner closes child stdin for one-shot commands and sets `PWD` to the supplied working
directory. Prompts are passed in arguments; an interactive stdin conversation is not implemented.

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
