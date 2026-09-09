# Adding an adapter

Adapters translate Loom's stable maps into external tool calls and normalize results back into Loom's
contracts. They belong in `apps/loom_adapters`; command execution itself should normally go through
`loom_runtime`.

For the current adapters' exact flags, option precedence, permission boundaries and result handling,
see [Agent integrations](agent-integrations.md). For future agent-to-Loom tools, see the
[MCP server guide](../design/mcp-servers.md). OpenCode and Claude use `loom_worker_mcp` for opt-in
connection injection; adding another coding adapter does not automatically add tested MCP support.

## Available behaviours

| Behaviour | Callback | Current implementation |
| --- | --- | --- |
| `loom_planner_adapter` | `plan(Objective, Options)` | `loom_planner_adapter_claude`, `loom_planner_adapter_ollama` |
| `loom_worker_adapter` | `run(TaskPackage, Options)` | `loom_adapter_opencode`, `loom_adapter_claude`, `loom_adapter_codex`, `loom_adapter_antigravity`, `loom_adapter_mistral` |
| `loom_review_adapter` | `review(Package, Options)` | `loom_review_adapter_claude`, `loom_review_adapter_ollama` |
| `loom_notification_adapter` | `notify(Notification, Options)` | `loom_notification_adapter_log` |

Return `{ok, Map}` on success and `{error, Reason}` on failure. The worker behaviour specifically expects
an error map so execution metadata can be retained.

## Implementation steps

1. Add a module under `apps/loom_adapters/src` and declare the appropriate `-behaviour`.
2. Implement the callback without embedding global configuration in the module.
3. Put process execution behind `loom_runtime:run/3` unless the adapter has a strong reason not to.
4. Normalize external output into the required maps and return structured errors.
5. Add EUnit tests under `apps/loom_adapters/test` with a fake runtime or deterministic command.
6. Configure the module in `config/sys.config` and verify the application/release build.
7. Document any required executable, credential, model, or result limitation.

## Planner contract

The objective map contains `objective`, `constraints`, `non_goals`, `suggested_decomposition`,
`acceptance_criteria`, `requested_by`, `autonomy_level`, and `raw`.

A planner returns a graph with a non-empty `tasks` list. Each task requires:

```erlang
#{
  id => <<"short-stable-id">>,
  title => <<"Human title">>,
  description => <<"Bounded task package">>,
  acceptance_criteria => [<<"Observable outcome">>],
  dependencies => [<<"another-task-id">>],
  expected_files => [<<"optional/path">>],
  priority => normal
}
```

Priority may be `critical`, `high`, `normal`, or `low`. Loom validates IDs, dependencies, and cycles
after the adapter returns.

## Worker contract

The task package contains task ID, title, description, acceptance criteria, expected files, base commit,
branch, and worktree. The adapter should run only the bounded task in the supplied worktree and return
the runtime result plus any available commit, changed-file, token, model, and cost metadata.

Options may include `command`, explicit `args`, `extra_args`, `runtime`, `runtime_options`, `timeout_ms`, `model`, and
the scheduler-supplied `execution_id`. Do not build commands by concatenating untrusted shell strings;
the local runtime accepts an executable and argument list.

Local coding adapters share `loom_worker_prompt` and `loom_worker_cli`. Keep provider flags in the
individual adapters and reuse the common runtime/metadata handling. Add contract coverage to
`loom_coding_adapters_tests`, including model selection, literal prompt arguments, environment handling,
failure output and worktree/timeout propagation.
The shared prompt explicitly includes the assigned worktree and branch. Antigravity also registers
that worktree with `--add-dir` before other directories; its native tools may otherwise select the main
checkout from Git metadata despite the process working directory.

## Review contract

The review package includes task metadata, latest validation result, diff, commits, branch, and worktree.
Return:

```erlang
#{
  verdict => accept | revision_required | reject,
  feedback => <<"Explanation">>,
  findings => [<<"Finding">>]
}
```

Invalid output or adapter failure is normalized to `revision_required`, which consumes retry policy and
can eventually escalate to the operator.

## Notification contract

Notifications include project/task IDs, type, recipient label, report content, and timestamp. An adapter
may return `ok` or `{ok, DeliveryMetadata}`. Failures are contained, persisted, and emitted as
`notification_failed` events.

## Runtime and store extensions

Execution runtimes implement `loom_runtime_backend:run(Command, Args, Options)`. Runtime results should
preserve exit status, output, timing, location, timeout, and execution identity.

Persistence backends implement `loom_store_backend`. A non-ETS backend must preserve the record/event
contract and define how large logs and recovery are handled. Adding a durable store is a larger
architectural change than adding an external-agent adapter.

## TUI backends

`loom_tui_backend` is a presentation data contract, not an agent adapter. Its implementation belongs to
the hosting client. `loom_cli` supplies `loom_tui_rpc`; tests supply in-process modules. Keep TUI backends
on the public `loom_api` surface.
