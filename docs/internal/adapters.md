# Adapter contracts

Adapters translate Loom's maps into external calls and normalize results. They live
in `apps/loom_adapters`; process execution normally goes through `loom_runtime`.
User-facing selection and permissions belong in [Coding agents](../agents.md).

## Behaviours

| Behaviour | Callback | Implementations |
| --- | --- | --- |
| `loom_planner_adapter` | `plan(Objective, Options)`; optional `clarify/2`, `replan/2`, `assess/2` | Claude; Ollama supports plan, clarification, and repair |
| `loom_worker_adapter` | `run(TaskPackage, Options)` | OpenCode, Claude, Codex, Antigravity, Mistral |
| `loom_review_adapter` | `review(Package, Options)` | Claude, Ollama |
| `loom_notification_adapter` | `notify(Notification, Options)` | Local log |

Planner and review callbacks return `{ok, Map}` or `{error, Reason}`. Workers return
`{ok, Map}` or `{error, Map}` to preserve execution evidence. Notification callbacks
also allow plain `ok`.

## Add an adapter

1. Declare the appropriate behaviour in a new module under `apps/loom_adapters/src`.
2. Accept configuration through options; use an executable and argument list instead
   of concatenating untrusted shell strings.
3. Normalize results and retain structured failure information.
4. Add contract tests using a fake runtime or deterministic command.
5. Configure the module and verify application and release builds.
6. Document executable, credential, model, and result limitations.

Adding a coding adapter does not automatically add MCP support. OpenCode and Claude
use `loom_worker_mcp`; other adapters reject the opt-in MCP option. Shared
`loom_mcp_config` builds per-process connection configuration for workers and planning.
The scope and transport contract is documented in [MCP design](design/mcp.md).

## Planner

The objective map contains `objective`, `constraints`, `non_goals`,
`suggested_decomposition`, `acceptance_criteria`, `requested_by`, `autonomy_level`,
`raw`, and `clarifications` (recorded operator answers, initially empty).
The adapter returns a graph with a nonempty `tasks` list:

```erlang
#{tasks => [#{
  id => <<"short-stable-id">>,
  title => <<"Human title">>,
  description => <<"Bounded task package">>,
  acceptance_criteria => [<<"Observable outcome">>],
  dependencies => [],
  expected_files => [<<"optional/path">>],
  priority => normal
}]}
```

`expected_files` and `priority` are optional. Priority is `critical`, `high`, `normal`,
or `low`. Loom validates the graph, including unique IDs, known dependencies, and
absence of cycles, before creating project-qualified task IDs.

When essential information is missing, `plan/2` may instead return
`#{tasks => [], clarification => #{question => <<"...">>, reason => <<"...">>}}`.
Atom or binary keys are accepted. Questions and reasons must be nonempty UTF-8
strings of at most 2048 bytes. A response containing tasks and a clarification is
rejected. The shared Claude/Ollama schema permits an empty task list for this
response; the core still rejects an empty graph without a valid clarification.

The planner saves an intake before returning to the operator. Answered rounds
include the question, reason, answer, actor, timestamp, and the question's baseline
revision. Resumption supplies that history separately from the unchanged objective
and opens fresh repository context. The core owns requester and autonomy metadata;
model output cannot replace them. Initial-intake questions use this `plan/2` response,
while technical worker questions use the separate optional `clarify/2` callback.

With `repo_path` configured, `loom_planner` adds a bounded `repository_context` to the
objective map and supplies a private `repository_snapshot` adapter option. It rejects
a changed baseline reference after generation, before starting a project.

Claude planning can use the optional MCP configuration in its adapter options.
It obtains a planning scope, advertises only repository tools, disables native tools,
and uses strict MCP configuration and a turn limit. Runtime duration is bounded by
the shorter runtime/session timeout. Complete `args` and `extra_args` overrides are
rejected in this mode. Cleanup revokes the token even on runtime failure; an expired
session cannot return a successful plan.

The adapter adds trusted `planning_context` evidence to the graph result; the core
stores it on the project and its validation event. Evidence contains the baseline,
limits, call count, returned bytes, and bounded tool-call records, without tokens
or file contents. Claude error envelopes cannot be accepted as partial graphs.

Without MCP, Claude planning uses the initial context and one structured response.
Claude review and the Ollama adapters remain direct generation. Ollama planning
receives the initial repository context but rejects MCP configuration. Clarification
and repair use the separate optional callbacks below.

### Clarification and repair callbacks

`clarify/2` answers a blocking technical worker question or defers it to the operator.
Its claim, deadline, and response contract are described in
[MCP design](design/mcp.md#planner-clarification-ownership).

`replan/2` receives a package containing the objective, failed task, original baseline,
current graph, recent execution/validation/review/repair histories, history counts,
shared findings/resolutions, and committed repository context. Truncation is explicit.
A private `repository_snapshot` option pins reads to the failed worktree's HEAD.
The core checks that reference again after generation.

Return `{ok, Response}` using binary protocol keys:

```erlang
#{<<"decision">> => <<"repair">>,
  <<"instructions">> => <<"Fix the parser while preserving its existing contract">>,
  <<"reason">> => <<"Validation found an empty-input failure">>,
  <<"tasks">> => []}
```

Alternatively, return `decision: operator` with a nonempty reason, empty instructions,
and an empty task list. Repair instructions must be nonempty UTF-8 text of at most
8192 bytes; reasons are at most 2048 bytes. The protocol payload is limited to 65536
encoded bytes and rejects extra top-level fields, except adapter metadata under
atom keys `runtime` and `planning_context`.

`tasks` contains at most ten follow-ups using the initial task schema. Dependencies
refer only to other returned follow-up IDs. The core attaches roots to the repaired
task, allocates project-qualified IDs, and redirects unstarted consumers to the
follow-up leaves. It validates the full DAG and preserves the original task's
criteria and history. New prerequisites for the failed task are unsupported.

Claude rejects `args`/`extra_args` overrides for clarification and repair. Without
MCP it disables native tools and ambient MCP servers; with MCP it uses the existing
read-only planning scope. Ollama uses the same response schema with repository
overview only and rejects MCP settings. Missing callbacks or malformed responses
escalate; they never grant approval or silently retry. Project limits, deadlines,
and capacity admission are owned by `loom_repair_coordinator`, not the adapter.
See [repair configuration](../configuration.md#automatic-repair-and-replanning).

### Objective assessment callback

Optional `assess(Package, Options)` evaluates the original objective after every task
integrates. Its package includes the round, unchanged objective and operator answers,
current task graph, retained execution/validation/review and merge evidence, shared
findings with revision applicability, and the integrated target's repository overview.
`Options.repository_snapshot` pins read-only inspection to that target revision;
the historical planning `base_ref` is not used. Histories retain the latest three
entries with explicit counts. Oversized objective/answer context escalates intact.

Return `{ok, Response}` with binary protocol keys and values:

```erlang
#{<<"decision">> => <<"accepted">>,
  <<"reason">> => <<"The integrated implementation meets the original contract">>,
  <<"criteria">> => [#{<<"index">> => 1, <<"status">> => <<"met">>,
      <<"explanation">> => <<"The committed implementation covers empty input">>,
      <<"evidence_ids">> => [<<"repository:src/parser.erl">>]}],
  <<"tasks">> => []}
```

Report every original criterion exactly once by its one-based index. Status is
`met`, `unmet`, or `unknown`; each `met` entry cites at least one supplied evidence
ID or `repository:<path>` from a successful, revision-matched MCP file read.
Listings alone do not create file evidence. Coverage and references are checked
mechanically; whether evidence proves the criterion remains model judgment.

Decision `accepted` requires all criteria met and no tasks. `followup` requires an
unmet criterion, no unknown criteria, and a nonempty DAG of at most ten tasks using
binary task-schema keys and nonempty acceptance criteria. Dependencies reference
only returned IDs; the core attaches roots to all prior work and allocates IDs.
Roots use the assessed revision; descendants start from the target after their
predecessors integrate. Decision `operator` has no tasks and explains the gap.
Unknown criteria require operator escalation. No decision can waive merge approval
or change the original objective or autonomy.

The protocol permits at most 100 criterion reports, 20 references per report,
2048-byte reasons/explanations, and 131072 encoded payload bytes. Extra response
fields are rejected except trusted adapter metadata under atom keys `runtime` and
`planning_context`. The core owns capacity admission, project budgets, round/task
limits, cancellation, and a deadline covering queueing and generation.

Claude implements `assess/2` with strict MCP configuration and native tools disabled;
optional MCP uses the same read-only, expiring planning scope. Argument overrides
are rejected. Ollama does not implement this callback. Missing callbacks, errors,
invalid responses, and stale target revisions escalate. On a same-node supervisor
restart, existing terminal projects remain terminal; a non-terminal
acceptance-enabled project resumes under the same guard every other project
uses (see [Workflow stages](../configuration.md#workflow-stages)), including
one caught mid-assessment: the callback is read-only until its result is
applied, so an interrupted round loses only that in-flight call — its cost is
wasted, nothing else is unsafe — and a fresh call for the same round is
dispatched automatically after the restart. Reconciliation itself failing to
proceed safely (a store error, not this callback or its result) is the one
path that still stops the project, under `project_restart_requires_reconciliation`.
Stored task and assessment histories remain available, and no work is
replayed automatically.
See [objective acceptance configuration](../configuration.md#objective-acceptance).

## Worker launch

The task package includes task ID, title, description, acceptance criteria, expected
files, base commit, branch, worktree, and `repair_instructions` (empty on initial
execution). Shared `loom_worker_prompt` instructions
name the assigned worktree and branch and require a task-branch commit.

These arguments are generated by the checked-in adapters; compatibility with an
arbitrary external CLI version is not implied.

| Adapter | Default launch before the task prompt |
| --- | --- |
| `loom_adapter_opencode` | `opencode run`, optional `--model`, extra arguments |
| `loom_adapter_claude` | `claude --output-format json --no-session-persistence --permission-mode acceptEdits`, optional `--model`, extra arguments, `-p` |
| `loom_adapter_codex` | `codex exec --sandbox workspace-write --json --color never`, optional `--model`, extra arguments |
| `loom_adapter_antigravity` | `agy --output-format json`, assigned worktree via `--add-dir`, optional `--model`, extra arguments, `-p` |
| `loom_adapter_mistral` | `vibe --output json --trust`, extra arguments, `-p` |

Mistral model selection sets `VIBE_ACTIVE_MODEL`, replacing that entry while
preserving the rest of the environment. Codex omits explicit `--sandbox` when
`extra_args` includes `--approve-for-me`, because the tested CLI rejects the combination.
Automatic approval review is a live-fixture choice, not the default launch mode.
Antigravity registers the assigned worktree before other directories so native tools
choose the task checkout; its prompt also distinguishes native file tools from shell commands.

### Options and precedence

| Option | Behavior |
| --- | --- |
| `command` | Replace the executable |
| `extra_args` | Extend defaults while retaining the task prompt |
| `args` | Replace the entire generated argument list, including the prompt; rejected with MCP |
| `model` | Select a model through the provider's argument or environment convention |
| `runtime` | Override the runtime module |
| `runtime_options` | Supply environment, logging callback, and other runtime settings |
| `timeout_ms` | Override `runtime_options.timeout_ms` |
| `execution_id` | Carry scheduler-issued execution identity into the result |

The task worktree overrides `runtime_options.cwd`. The local runtime sets an absolute
`PWD` for that directory, overriding inherited or supplied stale values. Environment
maps and key/value lists are accepted. Stored task timeout is not automatically
forwarded to the runtime. `planner.worker_type` is task metadata; `worker_adapter`
selects the implementation that runs.

### Results and failures

`loom_worker_cli` preserves the runtime map and adds `task_id`, `branch`, `worktree`,
`adapter`, and the requested `model` when present. Runtime evidence includes execution
identity, exit status, combined stdout/stderr, timestamps, node, and OS PID. Requested
model metadata is not independent verification of the loaded weights. Coding CLI
tokens and costs are not yet consistently normalized.

The helper checks whole JSON output, then JSON lines. Recognized errors produce
`{error, Map}` with `reason => agent_reported_error` while preserving original output:

| Provider | Recognized signal |
| --- | --- |
| Claude | `is_error: true` |
| Codex | `type: "turn.failed"` |
| OpenCode | `type: "error"` |
| Antigravity | Nonempty `denied_actions` or status other than `SUCCESS` |
| Mistral Vibe | Approval callback with a `deny` decision, including array output |

These checks cover known shapes. A zero exit code does not prove edits, a commit,
or task completion; validation, review, and repository checks supply that evidence.
Use `loom_coding_adapters_tests` for literal prompts, model selection, environment,
worktree and timeout propagation, and error normalization.

## Review

The review package includes task metadata, latest validation result, diff, commits,
branch, and worktree. The verdict is `accept`, `revision_required`, or `reject`:

```erlang
#{verdict => accept,
  feedback => <<"Explanation">>,
  findings => [<<"Finding">>]}
```

Invalid output and adapter errors normalize to `revision_required`, consume retry
policy, and eventually escalate when attempts are exhausted. With repair enabled,
these outcomes and rejected reviews request a repair plan before another execution.

## Ollama transport

`loom_ollama` uses OTP `httpc` for a non-streaming `POST /api/chat`, temperature zero,
`think: false`, and a JSON schema in `format`. It normalizes returned model and token
metadata and reports HTTP, malformed-output, and truncation failures. Connection
timeout is at most ten seconds. `http_client` is injectable for deterministic tests;
user options and defaults are in [Coding agents](../agents.md#planner-and-reviewer).
It does not start a server or download a model.

## Notifications and other extension points

Notifications contain project/task IDs, type, recipient label, report content, and
timestamp. Return `ok` or `{ok, DeliveryMetadata}`; failures are contained, stored,
and emitted as `notification_failed` events.

Runtime backends implement `loom_runtime_backend:run(Command, Args, Options)` and
preserve status, output, timing, location, timeout, and execution identity. The local
backend also returns `output_bytes`, `max_output_bytes`, and `output_truncated`;
`output_limit` is a runtime error and must not be interpreted as successful partial
JSON. See [runtime limits](../configuration.md#local-command-output-and-cleanup). Store
backends implement `loom_store_backend`; durable storage also requires an explicit
log and restart-reconciliation design.

`loom_tui_backend` is a presentation contract implemented by the hosting client,
not an agent extension point. Keep it on the public `loom_api` surface.
