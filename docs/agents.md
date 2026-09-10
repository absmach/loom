# Coding agents

Loom separates planning, coding, and review. Each role can use its own adapter and
model. By default, Claude plans and reviews while OpenCode runs coding tasks.
Install and authenticate the selected CLIs separately, and make them available on
the `PATH` of the running Loom release.

## Select a coding agent

Set `worker_adapter` and `worker_options` in `planner.project_options` in
[`config/sys.config`](../config/sys.config). See the complete
[workflow configuration](configuration.md#configure-a-repository-workflow) for placement.

| Agent | `worker_adapter` | Executable | `worker_options.model` |
| --- | --- | --- | --- |
| OpenCode | `loom_adapter_opencode` | `opencode` | Provider/model identifier |
| Claude Code | `loom_adapter_claude` | `claude` | Claude model identifier |
| Codex | `loom_adapter_codex` | `codex` | Codex model identifier |
| Antigravity CLI | `loom_adapter_antigravity` | `agy` | Antigravity model slug |
| Mistral Vibe | `loom_adapter_mistral` | `vibe` | Configured model alias, passed as `VIBE_ACTIVE_MODEL` |

For example, the OpenCode entries are:

```erlang
worker_adapter => loom_adapter_opencode,
worker_options => #{
  command => "opencode",
  model => "provider/model",
  timeout_ms => 300000
}
```

Replace `provider/model` with an identifier configured in OpenCode. Omitting `model`
uses the agent's own configuration. `command` can be an absolute executable path.
`extra_args` extends the adapter's command arguments while retaining Loom's task prompt.

Loom integrates the agent CLI once. Changing the model behind OpenCode does not
require a new Loom adapter or model-specific support. The model and inference
provider must support the tool calls expected by OpenCode to read files, edit code,
and run commands. A text response alone does not establish that capability.

## Local inference

Configure a local provider in OpenCode, then select its provider/model identifier in
Loom. Loom does not select a local model by default, download weights, or manage the
inference server.

Choose a model, context size, and inference concurrency that fit the memory available
while your normal applications are running. Weight size alone does not account for
runtime memory, and a memory cap does not limit CPU heat. Bound sustained CPU usage
separately when running local inference. Provider templates, tool-call parsing, and model quality can affect
coding even when ordinary chat works. See [agent troubleshooting](troubleshooting.md#agents-and-local-models).

## Headless tool permissions

Workers need permission to edit their assigned worktree, execute verification
commands, and create task commits. Authentication and command permission are separate
settings. Configure the agent's policy for the repository before launching unattended work.

| Agent | Permission considerations |
| --- | --- |
| OpenCode | Uses its configured tool permissions and provider settings; required tools must be allowed without an interactive prompt. |
| Claude Code | Loom selects `acceptEdits`; command tools still need the appropriate policy, such as a scoped `--allowedTools` value through `extra_args`. |
| Codex | Loom selects `workspace-write`; Git operations may also need writable access to the repository metadata referenced by the task worktree. |
| Antigravity CLI | Use the `agy` CLI executable. Edit permission does not grant shell-command permission; configure command rules for the actual verification and Git operations. |
| Mistral Vibe | Loom launches with `--trust`; the selected Vibe agent and tool configuration still determine the available tools. |

Agent permissions do not approve Loom merges. A `supervised` objective still waits
at Loom's integration gate after successful validation and review.

## Planner and reviewer

Use `planner.adapter` and `planner.adapter_options` for planning, and
`planner.project_options.review_adapter` and `review_options` for review.
Optional worker-question and repair planning use their own `question_planner` and
`repair_planner` maps inside `planner.project_options`; they do not inherit the
initial planner settings. See [automatic repair](configuration.md#automatic-repair-and-replanning).
The Claude adapters accept a command and runtime options as shown in
[Configuration](configuration.md).

With a target repository configured, planning includes committed project instructions
and a file index. Enable [planning MCP](mcp.md#enable-repository-aware-planning) for
Claude to inspect source and tests before returning its task graph. Planning scopes
have separate permissions and budgets from worker executions.

Optional `loom_planner_adapter_ollama` and `loom_review_adapter_ollama` adapters use
structured generation from an existing Ollama server. Both accept:

| Option | Default | Meaning |
| --- | --- | --- |
| `model` | required | Installed model identifier |
| `base_url` | `http://127.0.0.1:11434` | Ollama server |
| `timeout_ms` | `300000` | Request deadline |
| `context_length` | `8192` | Context token limit |
| `max_tokens` | `2048` | Output token limit |
| `keep_alive` | `0` | Request unloading after generation |

The Ollama planner also supports structured clarification and repair responses.
These adapters generate a response directly; they do not run a repository tool
loop. Their configuration is independent of the coding worker's OpenCode provider.

## Shared context through MCP

OpenCode and Claude workers can use Loom's optional MCP server to read context,
publish findings, and ask questions. Follow the [MCP guide](mcp.md) to enable it.
The other coding adapters currently run without automatic Loom MCP integration.
