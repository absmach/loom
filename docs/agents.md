# Agent adapters

The generic Loom engine does not choose a model or invoke an agent CLI. Hosts
register operations. Loom Code provides `Loom.Code.Agent` and `Loom.Code.CLIAgent`
for coding work; other products can implement their own `Loom.Operation` modules.

## Configure a Loom Code provider

In trusted `coding.agent` configuration:

```elixir
%{
  module: Loom.Code.CLIAgent,
  options: %{
    provider: :codex,
    command: "/opt/bin/codex",
    extra_args: [],
    env: %{}
  }
}
```

Only `provider` is needed for a named profile; `command` overrides executable
lookup. Optional `model` selects the adapter's configured model argument.
Choose a model supported by your installed provider/account. Loom does not download
models, manage logins or verify which model actually served an invocation.

These are the profiles in this repository, not a promise of compatibility with
every provider version:

| Profile | Default executable | Output expected by this adapter |
| --- | --- | --- |
| `:codex` | `codex` | JSONL with a valid final response and completion marker. |
| `:claude` | `claude` | Verbose `stream-json` with a valid terminal response. |
| `:opencode` | `opencode` | `run --format json` with a valid completed response. |
| `:mistral` | `vibe` | Streaming output with the profile's final response shape. |
| `:antigravity` | `agy` | `stream-json` using the profile's final response shape. |
| `:command` | Required `command` | Direct JSON response; prompt is the final argument. |

Provider profiles set their own argument conventions, including permission modes.
Review [the invocation implementation](../packages/loom_code/lib/loom_code/cli_agent.ex)
and your installed tool's configuration before granting repository access. Custom
arguments, executables, environment and credentials must come from trusted host
configuration. Never accept them from objective text or browser parameters.

The repository records offline contract tests for all named profiles and a dated
live Codex check in the [Loom Code reference](../packages/loom_code/README.md#agents-and-process-cleanup).
That evidence does not establish live compatibility with all later CLI versions.
Do not invoke a paid/live agent as part of ordinary documentation or unit checks.

## Timeline instrumentation

With activity capture configured, Codex and Claude tool lifecycles and complete
OpenCode tool snapshots can populate the selected attempt's timeline. Claude model
messages additionally require `extra_args: ["--include-partial-messages"]`.
These extra messages count toward the normal process-output limit. Codex/Claude
rows measure event observation, including delivery and buffering; OpenCode rows
use producer-reported timestamps. Missing evidence stays unknown. See the
[supported mappings and qualification boundary](internal/design/provider-spans.md).

## Implement a custom agent

```elixir
defmodule MyApp.CodingAgent do
  @behaviour Loom.Code.Agent

  @impl true
  def execute(:plan, request, options) do
    # Call your service using request.worktree, request.objective and
    # request.state. Return a bounded plan, at most 1024 bytes.
    MyApp.AgentService.plan(request, options)
  end

  def execute(:code, request, options), do: MyApp.AgentService.code(request, options)
  def execute(:review, request, options), do: MyApp.AgentService.review(request, options)
end
```

`MyApp.AgentService` is an integration you implement. Required success shapes are:

| Stage | Result |
| --- | --- |
| Plan | `{:ok, %{"plan" => text}}`, at most 1024 bytes of plan text. |
| Code | `{:ok, json_map}`; the CLI adapter specifically expects a `"summary"` string. |
| Review | `{:ok, %{"approved" => boolean, "feedback" => text}}`, at most 1024 bytes of feedback. |

Return `{:error, reason}` for failure. Review inspects the current candidate and
validation evidence without editing files. Use the supplied worktree; do not switch
branches, push, merge, publish or change Git configuration from an agent callback.
The workflow's later candidate and publication stages own those transitions.

An error can follow external work. Do not retry provider requests secretly inside
an adapter unless your host has a proven bounded idempotency contract for that work.
The engine must retain uncertainty rather than accept an old partial response as
success. Keep error evidence bounded and remove secrets before returning it.

## Activity, reports and accounting

Operation options can include engine-owned activity and measurement callbacks.
Use `Loom.Activity.emit/2` and `Loom.Measurements.report/2` according to their SDK
contracts; the host supplies redaction and grants separate report authority.
Never emit raw prompts, credentials, private reasoning or provider JSON wholesale.

The built-in CLI adapter forwards allowlisted lifecycle labels and supported usage
observations. Codex/Claude attempt measurements require sufficient completed-stream
evidence. OpenCode step counters do not prove whole-attempt coverage. Unknown
measurements remain unknown. Configured model labels are separate from reported
model identities, and neither is a host-verified charge.

## Process behavior

Loom Code runs commands through its Linux process guard, with a bounded timeout and
64 KiB captured output. The helper cleans up descendant processes, including after
owner loss; it does not sandbox filesystem/network access. Put repository code and
provider permissions behind the isolation boundary required by your deployment.
This is a host decision; the engine does not provision remote executors or containers.
