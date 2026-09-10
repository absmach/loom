# Coding agents, local models and live acceptance

This guide describes the coding integration introduced in commit `c2df6d4` and the first Phase 3 MCP
worker slice, checked against the source on 2026-09-10. It explains the implementation and its limits. The
[live acceptance report](live-acceptance-2026-09-09.md) contains measured results and local evidence;
[Running Loom](../operators/running-loom.md) contains the complete release configuration.

## What changed

| Area | Implemented change | Verification or remaining limit |
| --- | --- | --- |
| Coding workers | Shared contract for OpenCode, Claude Code, Codex, Antigravity CLI and Mistral Vibe | All five have deterministic contract tests; four cloud workers passed the toy workflow |
| Local planning/review | Optional Ollama adapters using structured generation | HTTP/decoding contracts tested; no complete local planner/worker/reviewer live pass |
| Task context | Explicit assigned worktree and branch in worker instructions | Does not gather repository context for initial planning |
| Process execution | Child stdin receives EOF; `PWD` matches the assigned working directory | General descendant termination and bounded output remain unfinished |
| Failure handling | Selected structured CLI errors become worker failures even with exit code zero | External output parsing is not proof that work was completed |
| TUI | Unicode-safe rendering and truncation, including task titles | Covered by regression tests |
| Acceptance tooling | Real objective, worker commit, validation, review, approval, merge and notification checks | One disposable toy task; no crash recovery or replanning proof |
| Minimal Phi-4 | Opt-in resource-limited test profile with compact tools and a custom model template | Native tool invocation demonstrated; coding acceptance still fails |
| MCP | Four scoped stdio tools, OpenCode/Claude launch configuration, shared records and operator resolution | Native wire/OpenCode discovery and live Claude communication pass; planner integration remains |

Adding several worker adapters does not automatically create a collaborative conversation between
agents. Loom coordinates workers through task packages, repository branches and workflow state. The
opt-in [MCP connection](../design/mcp-servers.md) now lets a running OpenCode/Claude worker query shared
records, publish findings and request clarification. It does not yet provide planner-side repository
investigation or project-level replanning.

## Three separate agent roles

1. **Planner:** receives the objective, constraints, non-goals, suggested decomposition and acceptance
   criteria. It returns a task graph; Loom validates its structure and materializes the tasks.
2. **Worker:** receives one task package and operates in its assigned Git worktree. It is responsible
   for producing the requested changes and committing them on the task branch.
3. **Reviewer:** receives the task, validation result, commits and diff. It returns a verdict, feedback
   and findings. Loom applies the workflow's retry, escalation and approval policies.

These roles can use different providers. Selecting an OpenCode worker does not change the planner or
reviewer. The live runner uses Claude for both of those roles, even when the worker uses local Phi-4.
The default Claude planner/reviewer disable tools and use one structured response. The Ollama versions
also perform one generation, with no tool-execution loop. Neither currently investigates the repository
through MCP or performs project-level replanning.

## Worker launch contract

The scheduler starts `loom_worker`, which calls the configured worker adapter. Provider modules choose
their executable and arguments; `loom_worker_cli` applies shared runtime options and normalizes results.
The local runtime launches an executable with an argument list, not a shell-interpolated command.

| Adapter | Executable | Generated arguments before the task prompt |
| --- | --- | --- |
| `loom_adapter_opencode` | `opencode` | `run`, optional `--model`, extra arguments |
| `loom_adapter_claude` | `claude` | `--output-format json --no-session-persistence --permission-mode acceptEdits`, optional `--model`, extra arguments, `-p` |
| `loom_adapter_codex` | `codex` | `exec --sandbox workspace-write --json --color never`, optional `--model`, extra arguments |
| `loom_adapter_antigravity` | `agy` | `--output-format json`, assigned worktree via `--add-dir`, optional `--model`, extra arguments, `-p` |
| `loom_adapter_mistral` | `vibe` | `--output json --trust`, extra arguments, `-p` |

These are the flags constructed by the checked-in adapters, not a compatibility promise for every
version of the external CLIs. Authentication and provider configuration must already work in each CLI.
Mistral model selection is the exception to the `--model` convention: the helper sets
`VIBE_ACTIVE_MODEL`, replacing an existing value while preserving other environment entries.

Codex omits the explicit `--sandbox` argument if extra arguments contain `--approve-for-me`, because
the tested CLI rejects that combination. The live fixture selects automatic approval review and adds
the scratch repository's Git metadata directory. That choice is not the adapter's default.

### Options and precedence

| Option | Behavior |
| --- | --- |
| `command` | Replace the executable, for example with a controlled wrapper |
| `extra_args` | Extend provider defaults while retaining the generated prompt |
| `args` | Replace the whole generated argument list, including the task prompt |
| `model` | Select the worker model; Mistral uses the environment convention above |
| `runtime` | Replace the runtime module, mainly for tests or another execution backend |
| `runtime_options` | Supply environment, logging callback and other runtime settings |
| `timeout_ms` | Override the same key inside `runtime_options` |
| `execution_id` | Propagate scheduler execution identity into the runtime result |

The task package's worktree overrides `runtime_options.cwd`. The runtime also sets an absolute `PWD`
for that directory, overriding an inherited or supplied stale value. Environment maps and key/value
lists are both accepted. A task's stored timeout is not automatically the process timeout: configure
`worker_options.timeout_ms` explicitly.

For example, these entries belong inside `planner.project_options`, alongside repository and workflow
settings from the operator guide:

```erlang
worker_adapter => loom_adapter_claude,
worker_options => #{
  model => "sonnet",
  timeout_ms => 300000,
  extra_args => ["--allowedTools", "Bash(git *)", "Bash(sh verify.sh)"]
}
```

Set `planner.worker_type` consistently for task metadata. The module in `worker_adapter` determines
which implementation runs; the label alone does not select a provider.

### Shared instructions and result metadata

`loom_worker_prompt` includes the task title, description, acceptance criteria, expected files,
completion requirements, assigned worktree and assigned branch. Its default completion requirement is
to commit on the task branch. Branch/path instructions complement runtime working-directory selection;
they are not an operating-system sandbox.

`loom_worker_cli` preserves the runtime map and adds `task_id`, `branch`, `worktree` and `adapter`.
When requested, `model` is also recorded. Runtime evidence includes execution ID, exit status, combined
stdout/stderr, timing, node and OS PID. The recorded model is the requested selection; a custom wrapper
could execute something else. Coding CLI token and cost fields are not yet extracted into normalized
accounting. Budget enforcement based on reported costs cannot account for an unreported provider bill.

### Exit status and structured errors

The shared helper tries a whole JSON document and then individual JSON lines. Original output remains
in the result. Recognized provider errors become `{error, Map}` with `reason => agent_reported_error`:

| Provider | Recognized error signal |
| --- | --- |
| Claude | `is_error: true` |
| Codex | `type: "turn.failed"` |
| OpenCode | `type: "error"` |
| Antigravity | Nonempty `denied_actions`, or a status other than `SUCCESS` |
| Mistral Vibe | Approval callback with a `deny` decision, including callbacks in an array |

This is deliberately a limited set of known output shapes. A zero exit code or unrecognized response
can still accompany missing edits, truncated output or an incomplete task. The Phi-4 retest exercised
that case: the process exited, but validation rejected the unchanged files. Keep workflow validation,
independent review and commit checks enabled.

## Antigravity: permissions and worktree fixes

Authentication succeeded before coding did. Headless shell authorization is separate from file-edit
authorization; `accept-edits` did not grant Git and verification commands. With explicit user approval,
the test temporarily added `command(git)` and `command(sh verify.sh)` to the CLI settings. Both entries
were removed afterward and the original file was verified byte-for-byte. No global permission change
is shipped or applied by Loom's acceptance script.

The adapter also addresses three observed execution problems:

- Register the assigned worktree before additional directories so native tools select the task checkout.
- Use native inspection/editing tools, and run permitted Git and verification commands individually.
  A compound command that also invokes an unapproved program can still be denied.
- Omit `ArtifactMetadata` when creating ordinary repository files through `write_to_file`.

Provider tool permissions authorize operations during a worker session. Loom's supervised approval
authorizes integration of the resulting change. Passing one gate does not bypass the other. The
[operator guide](../operators/running-loom.md#coding-bot-selection) records the exact temporary test rules.

## Optional Ollama planner and reviewer

`loom_planner_adapter_ollama` and `loom_review_adapter_ollama` reuse the Claude adapters' prompts,
schemas and decoders. Their shared `loom_ollama` module sends a non-streaming `POST /api/chat` through
OTP `httpc`; `inets` was added to the adapter application's dependencies. It does not launch a server
or download weights.

| Option | Default | Meaning |
| --- | --- | --- |
| `model` | Required, nonempty | Installed model to request |
| `base_url` | `http://127.0.0.1:11434` | Ollama endpoint; trailing slash is normalized |
| `timeout_ms` | `300000` | HTTP request timeout; connection timeout is at most 10 seconds |
| `context_length` | `8192` | `num_ctx` sent to Ollama |
| `max_tokens` | `2048` | `num_predict` sent to Ollama |
| `keep_alive` | `0` | Request model unloading after generation |
| `http_client` | `httpc` | Injectable HTTP client module for contract tests |

Requests use temperature zero, `think: false`, and the role's JSON schema in `format`. Completed
responses retain model and input/output token counts when available. Missing models, HTTP failures,
invalid envelopes, incomplete responses and `done_reason: "length"` return errors; they do not become
successful plans. Parsed results still pass through Loom's normal graph/review handling.

These defaults are not the minimal Phi-4 worker settings. The dedicated worker test uses OpenCode's
OpenAI-compatible connection to a private Ollama server; it does not use these planner/reviewer modules.
Changing one role's context length does not configure the other roles.

## Runtime and terminal fixes

The runtime now opens an output-only port so one-shot commands receive EOF on stdin. Previously a CLI
that inspected piped input could wait until timeout. Task input remains in arguments/environment.
The `PWD` correction prevents workspace discovery from selecting Loom's own checkout while the process
working directory points at the task. Tests cover both regressions.

This runtime combines stderr with stdout and is not an interactive protocol session manager. In
particular, it cannot directly serve as an MCP stdio transport, which needs continuing bidirectional
messages and a clean protocol output stream. An MCP-capable coding CLI can own its own MCP subprocess;
Loom would still need to configure and scope that connection.

TUI rendering/sanitization now accepts Unicode character data. The previous byte-oriented conversion
could crash when truncation inserted an ellipsis; regression coverage also includes Unicode task titles.
This is a presentation fix and does not add persistent conversation history. ETS remains ephemeral.

## Reproducing the acceptance checks

Build the client and release before live tests:

```sh
rebar3 escriptize
rebar3 release
python3 scripts/run_live_acceptance.py --worker claude --approve-fixture
```

The worker selector also accepts `codex`, `antigravity`, `mistral` and `opencode`. `--model` selects only
the worker model; otherwise the CLI default applies. `--timeout` defaults to 600 seconds overall.
Workers have a separately configured 300-second timeout, planning/review 180 seconds, and fixture
verification 10 seconds. Required CLIs must already be installed and authenticated.

The runner creates a scratch repository, named Erlang node and one-task/one-worker configuration under
`/tmp/loom-live-*`. It uses the packaged CLI and release application artifacts. It checks the actual
worker commit, validation and review before capturing a TUI snapshot. `--approve-fixture` permits
automatic approval only after checking the exact two-file change, file modes, clean worktree and
unchanged `main`. It then checks the merge, reruns verification and requires the completion notification
through Loom's log adapter. Without that flag it captures the pending approval state, exits nonzero
with a rerun instruction, and stops the test node; it is not a persistent approval session or a full
automatic objective-to-merge pass.

`scripts/loom_live_observer.erl` writes snapshots for this test process; it is not an MCP server or
production API. `result.json` records a successful full pass. Failed runs retain logs/snapshots and exit
nonzero; they may have no result file. The runner attempts process-group cleanup and Linux cleanup of
workers whose working directories remain inside its exact scratch workspace. This test-specific cleanup
does not solve the production runtime's descendant-termination limitation.

| Live worker | Recorded result |
| --- | --- |
| Claude Code | Pass, 71 seconds |
| Codex | Pass, 121 seconds |
| Antigravity | Pass, 94 seconds with temporary permissions, subsequently restored |
| Mistral Vibe | Pass, 93 seconds |
| OpenCode + Phi-4 Mini | Response probe passes; coding fails despite a successful native `pwd` call |

The current EUnit run passed 136 tests (129 before the MCP slice). Contract tests cover argument literals, model selection,
environment preservation, worktree/timeout propagation, error envelopes and Ollama response handling.
Live coding tests add provider evidence but do not establish general coding quality, replanning or
crash recovery. MCP has its own [acceptance evidence](mcp-acceptance-2026-09-10.md), including scope and
configuration tests and an actual producer/consumer clarification flow.

### Minimal local diagnostic

```sh
python3 scripts/run_phi4_acceptance.py --timeout 180 --approve-fixture
```

This Linux/systemd-only wrapper uses installed Phi-4 Mini Q4_K_M weights (about 2.5 GB), with no download
or global model/profile change. A private store links existing blobs. The whole scope is limited to
4 GiB RAM, no swap and two cores' worth of CPU; the process is pinned to up to two physical cores.
It permits one inference slot and uses 2048 context tokens, 128 output tokens, batch size 64, two model
threads, flash attention and Q8 KV cache. The private server keeps the model briefly between turns and
is stopped afterward. Profile and resource evidence remain under `/tmp/loom-phi4-*`.

`opencode_phi4_compact.mjs` shortens the native Bash description while retaining native execution and
permissions. `phi4_tools.gotmpl` adjusts function definitions and history serialization and permits the
JSON-array call form observed from this model. These are opt-in diagnostics for the tiny fixture.
The September 9 retest peaked at 3.87 GiB and finished within 180 seconds, but produced malformed
subsequent calls and no edits/commits. The [follow-up investigation](phi4-debug-2026-09-10.md) found a
missing OpenCode model capability: without `temperature: true` in the model definition, OpenCode
omits the agent's numeric temperature and Ollama's OpenAI endpoint substitutes 1.0. The corrected
profile transmits zero and passes a native file-read/tool-result round trip. Full coding acceptance
still fails; increasing a timeout alone did not resolve it.

`python3 scripts/check_phi4_request.py` verifies the actual OpenCode request against a local capture
server without starting Ollama or performing inference. It checks the temperature, model, token limit
and available tool; its expected HTTP 400 stops the CLI before any model could run.

The later [small-Qwen comparison](small-model-acceptance-2026-09-10.md) tested the installed 0.5B and
1.5B Qwen2.5-Coder models under a user-approved 16 GiB ceiling. Both failed to complete native tool
and coding checks, despite peaks below 2.5 GiB. `run_small_model_acceptance.py` captures rendered
prompts and repairs another verified defect—Qwen function definitions rendered as Go structs rather
than JSON—in its private profile. Neither failure is evidence that OpenCode failed to launch.

Subsequent Qwen3.5 0.8B and 2B checks passed native file edits, verification and commits at 3.00 GiB
and 4.12 GiB peak memory respectively. The compact plugin now exposes native Bash exit codes in
model feedback, where OpenCode otherwise included only output text. See the
[current local check](testing.md#local-opencode-coding-check) for reproduction. These model profiles
are diagnostic fixtures; Loom's OpenCode adapter remains generic and does not require per-model
support or acceptance tests. These direct worker checks do not establish Loom planner/reviewer,
MCP or merge acceptance.

`scripts/run_e2e.sh` remains a separate no-tools connectivity probe. It requires an explicitly selected
local model and does not download by default. It now enables flash attention so the requested quantized
KV cache is actually used. A `LOOM_OK` response proves connectivity, not coding or MCP capability.

## Source map

- [Worker prompt](../../apps/loom_adapters/src/loom_worker_prompt.erl) and
  [CLI helper](../../apps/loom_adapters/src/loom_worker_cli.erl)
- [Worker contracts](../../apps/loom_adapters/test/loom_coding_adapters_tests.erl) and
  [Ollama contracts](../../apps/loom_adapters/test/loom_ollama_tests.erl)
- [Local runtime](../../apps/loom_runtime/src/loom_runtime_local.erl)
- [Live runner](../../scripts/run_live_acceptance.py) and
  [Phi-4 wrapper](../../scripts/run_phi4_acceptance.py)
- [MCP design and outstanding implementation](../design/mcp-servers.md)
