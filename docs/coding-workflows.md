# Coding workflows with Loom Code

Loom Code is an Elixir application embedded through the same SDK as other Loom
hosts. It supplies Git workspace operations, agent planning/code/review, validation,
a candidate commit and gated local publication. Your host supplies its database,
authentication, repository permissions and agent credentials.

## Requirements and setup

Use Linux with `/proc`, Git and a C compiler (`cc`, or `CC`) when building the
process guard. The compiled guard ships in the release. Install and authenticate
the chosen coding CLI separately. Running real agent stages can use that account's
quota; ordinary deterministic tests do not invoke live providers.

Add `{:loom_code, path: "../loom/packages/loom_code"}` to your host dependencies.
Start and own a migrated PostgreSQL pool as described in [Embedding](embedding.md)
and [Configuration](configuration.md). Then supervise one coding instance:

```elixir
# pool, receipt_key and MyApp.CodePolicy are supplied by your host.
# receipt_key must be stable secret bytes (at least 32 bytes), loaded from
# private storage, rather than regenerated each boot.
children = [
  {Loom.Code,
   id: "coding", name: MyApp.Coding,
   storage: {:postgres, pool},
   authorization: %{module: MyApp.CodePolicy, options: %{}},
   coding: %{
     repositories: %{
       "backend" => %{
         path: "/srv/repos/backend", base_ref: "main",
         checks: [{"mix", ["test"]}],
         evaluation_lockfiles: ["mix.lock"]
       }
     },
     workspace_root: "/srv/loom-code/worktrees",
     receipt_key: receipt_key,
     timeout_ms: 300_000,
     agent: %{module: Loom.Code.CLIAgent, options: %{provider: :codex}}
   }}
]
```

This is a supervision fragment, not a complete host application. Adapt the
[embedded example's lifecycle](../examples/embedded_host/lib/embedded_host/application.ex)
to stop the coding host on database/pool ownership loss. Alternatively,
`Loom.Code.Application` can start configured `:loom_code, :instances`; choose one
supervision path per instance. Starting the package alone does not configure a
repository, agent or running coding instance.

Configure executable/argument pairs for 1–4 validation commands. Shell expansion
only happens if your host explicitly chooses a shell. Repository aliases resolve
through this trusted configuration; an objective cannot select arbitrary paths.
Optional evaluation lockfiles/image digests describe evidence, not an automatically
provisioned build container.

## Submit an objective

Construct the context from the signed-in user's current repository access. Its
`scope.resource` must match the configured repository alias:

```elixir
context = %{
  schema_version: 1,
  scope: %{application: "my-product", tenant: "acme", resource: "backend"},
  actor: %{id: "alice", authority_ref: "current-host-grant"}
}

{:ok, %{workflow_id: id}} =
  Loom.Code.submit(MyApp.Coding, context, "request-123", "backend",
    "Add pagination to the results page and cover it with tests", max_rounds: 2)

{:ok, snapshot} = Loom.get(MyApp.Coding, context, id)
```

The policy must validate the actor/grant, not simply trust this map. Objective text
is 1–8192 bytes; it is a string rather than the old standalone Markdown intake
format. Use a stable command ID for this product request. Replaying the same request
must not become an unrelated new coding run.

## Execution and publication

The finite workflow creates a detached worktree, asks for a plan, then runs
code → validation → review for up to 1–5 configured rounds (default 2). Later rounds
carry accepted evidence forward without unnecessary agent calls. Progress guards
stop repeated candidates or unchanged repair evidence. Reviewers must not edit
files; edits invalidate that validation/review round.

Once validation and review succeed, Loom Code creates the candidate commit and
waits at `approval`. The host verifies a decision bound to its exact candidate,
evidence and policy revision:

```elixir
# Use a fresh waiting snapshot and an authentic host approval receipt.
{:ok, decision} =
  Loom.Workflow.decision(snapshot, "approval", "decision-123", :approve, verified_receipt)
{:ok, _} = Loom.decide_gate(MyApp.Coding, context, decision)
```

Loom Code then creates `refs/heads/loom-code/<workflow-id>` using Git compare-and-swap.
It does not advance `main`, push to a remote, open a pull request or merge it.
Those actions belong to separately authorized host integrations. Inspect the local
branch and diff using ordinary Git tools or the host's dashboard inspection panels.
Worktrees and Git objects remain for inspection; branch/path collisions fail rather
than overwriting unrelated work.

## Evidence and failure recovery

All coding stages are classified as uncertain mutations: an agent or command may
have written files or incurred a charge before failing. A timeout, invalid response,
process loss or revoked completion can suspend the run. Preserve the worktree,
command identity and receipt key, inspect the failed attempt and external evidence,
and use only supported explicit recovery. Do not automatically resubmit objectives
because a response was lost.

The host's approval policy is distinct from Loom Code's HMAC verification of
operation results. Persist the operation receipt key across restarts: the config
can generate one when omitted, which is convenient for disposable tests but cannot
preserve old receipt authority across boots.

The [agent guide](coding-workflows.md#agent-adapters) explains provider profiles and custom adapters.
The [package reference](../packages/loom_code/README.md) covers activity, inspection,
artifacts, candidate patches and evidence limits. The [operations guide](operations.md)
explains database and external-state recovery together.

## Agent adapters

The generic Loom engine does not choose a model or invoke an agent CLI. Hosts
register operations. Loom Code provides `Loom.Code.Agent` and `Loom.Code.CLIAgent`
for coding work; other products can implement their own `Loom.Operation` modules.

### Configure a Loom Code provider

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

### Timeline instrumentation

With activity capture configured, Codex and Claude tool lifecycles and complete
OpenCode tool snapshots can populate the selected attempt's timeline. Claude model
messages additionally require `extra_args: ["--include-partial-messages"]`.
These extra messages count toward the normal process-output limit. Codex/Claude
rows measure event observation, including delivery and buffering; OpenCode rows
use producer-reported timestamps. Missing evidence stays unknown. See the
[supported mappings and qualification boundary](archive/design/provider-spans.md).

### Implement a custom agent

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

### Activity, reports and accounting

Operation options can include engine-owned activity and measurement callbacks.
Use `Loom.Activity.emit/2` and `Loom.Measurements.report/2` according to their SDK
contracts; the host supplies redaction and grants separate report authority.
Never emit raw prompts, credentials, private reasoning or provider JSON wholesale.

The built-in CLI adapter forwards allowlisted lifecycle labels and supported usage
observations. Codex/Claude attempt measurements require sufficient completed-stream
evidence. OpenCode step counters do not prove whole-attempt coverage. Unknown
measurements remain unknown. Configured model labels are separate from reported
model identities, and neither is a host-verified charge.

### Process behavior

Loom Code runs commands through its Linux process guard, with a bounded timeout and
64 KiB captured output. The helper cleans up descendant processes, including after
owner loss; it does not sandbox filesystem/network access. Put repository code and
provider permissions behind the isolation boundary required by your deployment.
This is a host decision; the engine does not provision remote executors or containers.
