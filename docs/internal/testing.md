# Testing

Run commands from the repository root. Deterministic checks require no live agents;
live fixtures require their explicitly selected CLIs and credentials. Results and
previous investigations belong in [Validation history](validation.md).

## Architecture and Loom Code

```sh
python3 scripts/check_architecture.py
rebar3 eunit
cd packages/loom_code
mix test
mix format --check-formatted
MIX_ENV=prod mix release
```

The root workspace contains `loom_store`, `loom_core` and `loom_code`. The coding
suite, agent adapters, CLI/TUI, process helper and live fixtures belong to
`packages/loom_code`. The architecture check rejects product references in generic
core/store and native workflow-internal calls from the compatibility runner.
The generic store fixture also backs up and reads pre-extraction workflow tuples.

The native engine supports only read-only registered operations. The preserved
coding runner remains private to the product until effects are qualified; see
[ADR 0005](decisions/0005-loom-code-application.md).

## Elixir SDK and consumer checks

```sh
cd packages/loom_elixir
mix test
mix format --check-formatted
```

The eight SDK tests cover native facade/builders, named/via supervision, cancellation,
event scope, one-page delivery/acknowledgment, reconnect, authority revocation,
subscriber death, instance shutdown and loading Mnesia without starting a schema.
The supervisor restart test intentionally kills an instance and emits a report.

From the repository root:

```sh
python3 scripts/check_embedded_package.py
```

This creates a temporary local Git snapshot of the current engine/SDK sources.
Fresh consumers use either a path or the exact Git commit with `subdir`. Both
compile and run `examples/embedded_host` through normal Mix dependency resolution.
The original checkout is removed before the fetched consumer builds its production
release. Its release contains core/store/SDK and Mnesia, with no standalone coding
applications. Two boots prove previous runs remain queryable and that an already
running Mnesia instance retains a host-owned sentinel table. The fixture disables
the C compiler, uses no network/Hex packages, and cleans up its temporary files.

This is a source/build qualification, not publication of that temporary commit or
qualification of abrupt VM loss and external effects. The current validation uses
Elixir 1.20.2 / OTP 29 on Linux. Hosts configure Mnesia's stable directory/node and
load mode in their release; see the [SDK guide](../../packages/loom_elixir/README.md).

## Dashboard checks

```sh
cd packages/loom_dashboard
mix deps.get
mix test
mix format --check-formatted
cd ../../examples/dashboard_host
mix deps.get
mix test
mix format --check-formatted
```

The host tests exercise session/native authorization, revocation clearing rendered
content, escaped output, filter bookmarks, graph selection, attempts, approval
evidence, event paging, view teardown/reconnect and compiled static assets. The
package test covers deterministic DAG layout, including a shared dependency.

From the repository root, qualify an isolated pinned Git consumer and its release:

```sh
python3 scripts/check_dashboard_package.py
```

This resolves normal Hex dependencies (network or cache required), removes the
original source snapshot and CSS/JS asset sources, compiles a release, boots it
with Mnesia on a temporary loopback port, and checks the rendered page plus CSS,
hooks and host JS. It excludes coding applications and cleans up its process and
temporary files. Node/Tailwind are not invoked by this check.

For dashboard asset development and browser checks:

```sh
cd packages/loom_dashboard
npm ci
npm run build
npx playwright install chromium
cd ../../examples/dashboard_host
PHX_SERVER=true LOOM_MNESIA_DIR=/tmp/loom-dashboard-browser-fixture mix run --no-halt
# In another terminal, from the repository root:
node scripts/check_dashboard_browser.cjs
```

Use a fresh Mnesia directory for the six-run browser fixture. The script checks
URL filters, graph selection/pan/zoom, a workflow continuing across disconnect,
reconnection/catch-up, remount and mobile layout. It saves screenshots and a JSON
result under `/tmp/loom-dashboard`. `CHROMIUM_PATH` may select an existing browser;
`LOOM_DASHBOARD_URL` and `LOOM_SCREENSHOTS` override the host and output prefix.

These are deterministic fixture checks, not production load, fault-injection or
external-effect qualification. Dashboard actions remain a later implementation slice.

## Build and deterministic checks

```sh
rebar3 compile
rebar3 eunit
rebar3 xref
rebar3 escriptize
rebar3 release
```

| Check | Coverage |
| --- | --- |
| `compile` | Three workspace applications and dependency ordering |
| `eunit` | Deterministic application contracts and top-level wiring |
| `xref` | Undefined calls; public/callback/dynamic exports also produce expected unused-export warnings |
| `escriptize` | Client packaging, the Loom Code CLI and TUI |
| `release` | All Loom applications and required OTP dependencies |

Default `xref` also exits nonzero for unused public/callback exports. Record whether
undefined calls were found separately from those expected export warnings.

Tests live in `apps/*/test`. Cross-application wiring is covered by
[`loom_wiring_tests.erl`](../../packages/loom_code/test/loom_wiring_tests.erl). Git behavior uses
[`toy_repo`](../../test/fixtures/toy_repo); the live objective is
[`toy_objective.md`](../../packages/loom_code/test/fixtures/toy_objective.md).

EUnit uses fake adapters and temporary repositories and should not call cloud agents,
Ollama, or the network. The scheduler crash test deliberately terminates a supervised
worker and prints crash/supervisor reports; the suite should still end with zero failures.

The embedded foundation can be checked with:

```sh
rebar3 eunit --module=loom_protocol_tests,loom_workflow_tests,loom_store_generic_tests
```

It validates the shared `test/fixtures/embedded_workflow.term` graph and native
contracts, scoped native workflow execution and pre-extraction generic record
compatibility. The relocated coding instance tests separately cover legacy
context/capabilities, notifications, costs and coding service recovery.
Mnesia fixtures use temporary directories and restore application configuration.
Run these tests sequentially with other Mnesia tests because Mnesia owns a
node-wide schema. An orderly application restart is covered; abrupt VM loss and
remote effect reconciliation remain separate, pending qualification.

`loom_workflow_tests` runs the unchanged generic draft/review/gate fixture through
`loom_control` and `loom_query`, with explicit test policy and registered read-only
operations. It covers scoped status/events/listing, concurrent admission, gate
bindings/rejection, cancellation, revocation, output/input limits, deadlines, capacity
denial and suspended recovery across a Mnesia restart. Embedded trees contain no
repository, merge, coding review or model worker services. Large snapshot outputs
are omitted with a digest; status queries remain usable.

The worker clarification slice adds cases in `loom_context_tests`,
`loom_question_coordinator_tests`, and `loom_planner_adapter_claude_tests` for claim
ownership, operator-answer races, cancellation, project limits, owner death,
deadlines, operator deferral, task resumption, and restricted Claude configuration.
Dated results and resource limits are recorded in
[Validation history](validation.md#worker-to-planner-clarification-deterministic-validation).

Initial objective clarification is covered by `loom_intake_tests`, planner and
adapter tests, CLI tests, and the top-level wiring fixture. Cases cover no tasks
before an answer, resumption, duplicate and stale answers, cancellation, round and
retention limits, refreshed repository baselines, planner restarts and interruption,
private option omission, and preservation of supervised merge approval. These use
fake planner responses and temporary Git repositories; no live model is required.

Automatic repair is covered by `loom_repair_tests`, planner adapter contract tests,
scheduler tests, and top-level wiring. Fixtures exercise failure-driven repair and
follow-up integration, separate supervised approvals, preserved histories and criteria,
combined DAG validation, refusal to rewrite started consumers, task/project limits,
capacity and budget denial (including queued work), cancellation, deadlines, and
repository HEAD changes. These adapters are deterministic; no live generation is needed.

To run the focused repair cases on Linux with one allowed CPU, low priority, one
Erlang scheduler, and a 90-second deadline:

```sh
python3 - <<'PYTEST'
import os
os.nice(19)
os.sched_setaffinity(0, {min(os.sched_getaffinity(0))})
os.environ['ERL_FLAGS'] = '+S 1:1 +A 1'
os.execvp('timeout', ['timeout', '--kill-after=5s', '90s', 'rebar3', 'eunit',
    '--module=loom_repair_tests,loom_planner_adapter_claude_tests,loom_scheduler_tests,loom_wiring_tests'])
PYTEST
```

See [repair validation](validation.md#automatic-repair-and-replanning--september-10-2026)
for the earlier passing suite and its evidence limits.

Independent objective acceptance uses `loom_acceptance_tests` and
`loom_acceptance_protocol_tests`, with API/CLI/TUI coverage in their owning
applications. Cases cover criterion and citation validation, integration gates,
separate follow-up approvals, deadlines, shared capacity and budgets, cancellation,
stale revisions, bounded retry, and preserving evidence without replay on a
same-node supervisor restart. `loom_finding_applicability_tests` exercises commit,
ancestry, and tree compatibility, including unmerged branches and missing objects.

`loom_project_coordinator_tests` covers the same preserve-and-stop restart
behavior for projects without objective acceptance: it drives a task mid-run,
kills a project sibling to trigger a live one_for_all restart, and asserts the
restarted project stops as `failed`/`interrupted` with no tasks recreated and
the pre-restart stored task record untouched.

After packaging, check `_build/default/bin/loom-code --help`. With the release running,
check its `ping` command, client `projects`, and `tui` in a real terminal. Redirected
TUI output should produce one snapshot. Startup commands are in
[Getting started](../getting-started.md).

## Full workflow acceptance

[`run_live_acceptance.py`](../../packages/loom_code/scripts/run_live_acceptance.py) creates a disposable
copy of the toy repository and starts a separately named Loom node from release
artifacts. It uses real Claude planning and review with a selectable coding worker.

```sh
rebar3 escriptize
rebar3 release
python3 packages/loom_code/scripts/run_live_acceptance.py --worker claude --approve-fixture
```

`--worker` accepts `claude`, `codex`, `opencode`, `antigravity`, or `mistral`.
`--model` changes only the worker model; planner/reviewer selection remains Claude.
`--timeout` sets the overall deadline, defaulting to 600 seconds. This runner does
not start Ollama or download models.

`--approve-fixture` authorizes the fixture's operator action after it checks exact
counter/changelog contents, changed files, regular file modes, clean worktree, agent
commit, and the pending supervised gate. It checks that the target has not advanced
before approval, then verifies integration and completion notification. A full pass
requires `result.json` with `status: passed`.

Use `--repository-planning` to run the repository-aware variant:

```sh
python3 packages/loom_code/scripts/run_live_acceptance.py --repository-planning --worker claude --approve-fixture
```

It supplies a fixture with an existing response helper and requests a new health
route. Claude planning must read implementation and tests through MCP, and the plan
must identify the changed files. The runner checks preserved behavior, exact allowed
file changes, and that the added regression tests fail against the original
implementation before approving the candidate. Search/list transport is checked by
the wire fixture; the planner may read known file paths directly. Planner output is
retained in `planner.log`, and API snapshots include its scoped call evidence.

Without the approval flag, the runner stops at the approval gate and does not report a full
pass. It cleans up the test node; this is not a persistent session for later approval.

Install and authenticate selected CLIs first. Fixture permissions are scoped to
its commands and workspace. Claude receives Git/verification tool allowances; Codex
receives the scratch Git metadata path and `--approve-for-me` for automatic approval
review. Antigravity uses existing command rules and the runner does not edit global
settings. Vibe uses its configured fixture agent/tools and a bounded turn limit.
These fixture choices do not change the adapters' production defaults.

Evidence is retained under a unique `/tmp/loom-live-*` directory, including configuration,
logs, agent selection, API snapshots, and Git state. Cleanup terminates test process
groups and, on Linux, remaining processes whose working directory is inside the
unique fixture workspace. This cleanup does not prove general Loom runtime recovery.

## Phase 3 feedback acceptance

[`run_phase3_acceptance.py`](../../packages/loom_code/scripts/run_phase3_acceptance.py) exercises real
Claude repair, coding, review, and independent objective assessment in two separate
disposable repositories:

```sh
rebar3 escriptize
rebar3 release
python3 packages/loom_code/scripts/run_phase3_acceptance.py --approve-fixture --timeout 600
```

Initial graphs are deterministic fixture inputs. The repair scenario injects one
bad counter commit, requires a real validation failure, then requires Claude's
repository-grounded repair and resumed coding to reach approved integration and
objective acceptance. The unmet scenario deliberately omits a required changelog
from its first task. Assessment must add follow-up work or explicitly escalate the
unmet objective; declaring success at that point fails the fixture.

`--scenario repair` or `--scenario unmet` runs one case. `--timeout` covers the whole
invocation; default is 600 seconds. `--approve-fixture` permits only verified fixture
candidates: exact allowed file contents and modes, clean committed work, recorded
validation/review, and an unchanged target before approval. Every follow-up requires
its own approval. The runner checks successful MCP reads, assessment decisions,
completion ordering, and notifications. No models are downloaded or run locally.

Evidence under `/tmp/loom-phase3-*` includes objective and assessment packages,
raw model logs/results, API snapshots, per-approval records, Git repositories, and
`result.json`. A full pass requires both scenario results. This controlled fixture
does not establish live initial decomposition, intake/worker clarification, or
durable recovery. See the dated [validation history](validation.md) for actual runs.

## Worker-to-planner clarification acceptance

[`run_clarification_acceptance.py`](../../packages/loom_code/scripts/run_clarification_acceptance.py)
exercises a real Claude worker asking a blocking clarification question addressed
to the planner (`loom_ask_question`, `recipient: "planner"`) and a real Claude
`question_planner` answering it, in a disposable repository:

```sh
rebar3 escriptize
rebar3 release
python3 packages/loom_code/scripts/run_clarification_acceptance.py --approve-fixture --timeout 600
```

The fixture objective states a policy (single-region jobs use a 3-attempt retry
limit; cross-region jobs use 5) and that the job in question is single-region,
so the question is answerable from the objective's own text — `loom_clarification`'s
prompt otherwise correctly defers ambiguous or judgment-call questions to the
operator instead of answering, which would stall this fixture rather than exercise
the intended path. The runner polls for a `context_requests` entry with
`recipient: "planner"`/`blocking: true` reaching `status: "resolved"` and
`planner_status: "answered"`, extracts the confirmed integer (3 or 5) from the
live answer text, asserts the task actually passed through `waiting_for_context`
(the blocking path was genuinely exercised), and checks the merged repository
against whichever value the real planner returned — not a hardcoded expectation.

Evidence under `/tmp/loom-clarify-*` includes `snapshot.json` (the full API
status history, including every `context_requests` record), `worker.log`,
`before-approval.json`, and `result.json` on a pass. See the dated
[validation history](validation.md) for actual runs, including one real failure
mode this fixture caught (a worker re-asking an already-answered question, then a
denied Bash write attempt that the worker misreported as a success).

## MCP acceptance

[`run_mcp_acceptance.py`](../../packages/loom_code/scripts/run_mcp_acceptance.py) uses built escript and
release artifacts:

```sh
python3 packages/loom_code/scripts/run_mcp_acceptance.py
python3 packages/loom_code/scripts/run_mcp_acceptance.py --live --timeout 300
```

The default mode opens worker and planning stdio clients against a disposable node.
It exercises all repository tools, rejects worker mutations from planning, checks
shared context and operator resolution, and runs `opencode mcp list`. It requires
OpenCode but no model generation or download.

Live mode requires authenticated Claude. A producer publishes a finding and blocking
question, finishes into `waiting_for_context`, and releases capacity. The fixture
checks its exact expected question before answering it through the operator CLI.
A new producer execution reads the answer, and a dependent consumer retrieves and
acknowledges shared context.

This fixture supplies its graph, uses deterministic communication-evidence review,
and requires no coding changes or merge. It answers only its fixed test question.
Evidence is retained under `/tmp/loom-mcp-*`; temporary scope files, bridges, workers,
and the test node are cleaned up. See [MCP design](design/mcp.md) for the contract.

For an already configured OpenCode provider/model, `--opencode-model provider/model`
adds real model calls after wire setup. A dedicated per-process agent can only read
and publish Loom context. The check requires native tool events and new Loom audit
records showing a predecessor finding was read before acknowledgement publication.
This mode uses fixed execution scopes and does not exercise scheduler resumption.
It is separate from `--live`, which retains the Claude task-lifecycle fixture.

## Local OpenCode checks

The bounded [`run_small_model_acceptance.py`](../../packages/loom_code/scripts/run_small_model_acceptance.py)
requires Linux with a systemd user session, installed OpenCode/Ollama/Git, and existing
model weights. It downloads no weights and changes no global model configuration.

```sh
python3 packages/loom_code/scripts/run_small_model_acceptance.py --model qwen3.5:0.8b --task coding --threads 2 --batch 16 --timeout 300
```

Use `--models-dir /path/to/ollama/models` for another local store. Available profile
names are shown by `--help`; they are diagnostic fixtures, not the models supported
by Loom's generic OpenCode adapter.

| Option | Default | Limits or purpose |
| --- | --- | --- |
| `--model` | required | Installed model with a diagnostic profile |
| `--task` | required | `read`: native file read; `coding`: edit/verify/commit; `mcp`: native context read/publication |
| `--timeout` | 60 seconds | Whole-run deadline, 1–300 seconds |
| `--threads` | 1 | One or two pinned cores and inference threads |
| `--context` | 4096 tokens | 1024, 2048, or 4096 |
| `--batch` | 64 | 1, 16, or 64 |

The runner enforces a 16 GiB ceiling, no swap, CPU-only inference, low priority,
one loaded model, and one inference slot. Output is limited to 512 tokens. Model
admission failures stop before OpenCode starts; a ceiling does not guarantee that
much memory is currently available on the host.

The runner captures tool schemas, rendered prompts, HTTP streams, and native tool
events, and independently checks files and Git history. Task text goes through stdin.
The compact plugin in [`opencode_phi4_compact.mjs`](../../packages/loom_code/scripts/opencode_phi4_compact.mjs)
reduces tool descriptions and exposes native Bash exit status to the model. Native
Bash is allowed inside the disposable fixture.

A failed command may be repaired; passing still requires correct committed contents,
the expected branch, a clean worktree, independent verification, and an observed
successful standalone `sh verify.sh` call. Text that resembles a tool invocation is
not executed as a fallback. Read checks require an actual native file read and the
correct reported value. Neither task mode runs Loom's planner, reviewer, merge gate,
or MCP. `--task mcp` instead starts the communication fixture inside the same bounded
scope and uses the private local provider for native MCP calls. Its checks include
captured deterministic model requests, native tool completion, matching Loom read
and publication records, and unchanged repositories. No cloud model is invoked.
It requires packaged Loom artifacts in addition to the local tools.

A CPU-core ceiling still permits sustained load and heating. Available RAM does not
establish thermal headroom. Keep local generation opt-in and use existing evidence
and deterministic checks for changes that do not affect inference.

Advanced flags isolate tool formatting: `--constrained-tools` applies to Phi coding;
`--bare-tool-calls` and `--fenced-tool-calls` are mutually exclusive alternate Qwen
profiles. `--tool-format-hint` adds a native-call example. Qwen3.5 retains its native
renderer/parser and rejects these alternate-format options. These are experiments,
not production configuration recommendations.

Per-run evidence lives under `/tmp/loom-small-*`: `result.json`, model profiles,
rendered prompt, wire captures, logs, and repository. Test processes and regenerable
dependency caches are removed afterward.

## Provider and Phi diagnostics

The lightweight [`run_e2e.sh`](../../packages/loom_code/scripts/run_e2e.sh) checks only one no-tools
OpenCode response containing `LOOM_OK`:

```sh
LOOM_OLLAMA_MODEL=already-installed-model packages/loom_code/scripts/run_e2e.sh
```

It starts no Loom project and performs no coding. By default it creates a private
Ollama endpoint at `127.0.0.1:11435` with 2048 context tokens, one loaded model and
inference slot, flash attention, quantized KV cache, cloud disabled, and immediate
unload. It does not impose the small-model runner's systemd resource ceiling.

| Variable | Default | Effect |
| --- | --- | --- |
| `LOOM_OLLAMA_MODEL` | required | Explicit model selection |
| `LOOM_OLLAMA_HOST` | private endpoint | Use an existing endpoint instead |
| `LOOM_E2E_TIMEOUT_SECONDS` | `60` | OpenCode timeout |
| `LOOM_E2E_PULL` | `0` | Explicitly set `1` to permit pulling missing weights |
| `LOOM_E2E_KEEP` | `0` | Set `1` to retain temporary logs/configuration |

To inspect the outgoing Phi request without loading any model:

```sh
python3 packages/loom_code/scripts/check_phi4_request.py
```

This requires OpenCode and Git. A loopback HTTP capture server deliberately returns
HTTP 400; success means the request has the intended model, temperature, output
limit, and Bash tool. It stops its processes and retains evidence in a private
`/tmp/loom-phi4-request-*` directory.

The historical full-workflow diagnostic remains available as
`python3 packages/loom_code/scripts/run_phi4_acceptance.py --timeout 180 --approve-fixture`. It requires
installed Phi-4 Mini weights, Linux/systemd, OpenCode/Ollama, and cloud Claude planning
and review. Its private profile uses a 4 GiB/no-swap/two-core ceiling, 2048 context
tokens, and 128 output tokens. That ceiling describes this test profile, not the
host's installed RAM. It has not passed complete coding acceptance.

[`run_local_acceptance.py`](../../packages/loom_code/scripts/run_local_acceptance.py) attempts a
*fully* local workflow — `loom_planner_adapter_ollama` and
`loom_review_adapter_ollama` against a private Ollama server, not just the
coding worker — using the same toy fixture as `run_live_acceptance.py`:

```sh
rebar3 escriptize && rebar3 release
python3 packages/loom_code/scripts/run_local_acceptance.py --approve-fixture --timeout 900
```

It stages a second private model profile (`qwen3.5:4b`, already installed)
for planning and review alongside the existing `phi4-mini-loom` OpenCode
worker profile, reusing `run_phi4_acceptance.py`'s model-store-copy
approach without its systemd resource ceiling (this attempts a
functionality check, not a thermal/stability diagnostic). No global Ollama
configuration is changed and no weights are downloaded. **It has not passed
complete coding acceptance**: the installed local planner model does not
reliably produce output conforming to `loom_ollama:generate/3`'s
JSON-schema `format` constraint for Loom's planning schema. See
[validation history](validation.md) for the exact diagnosis.

## Checks for a change

Run focused EUnit coverage and `git diff --check` for code changes. Add escript and
release builds for wiring, CLI/TUI, configuration, or packaging changes. Run live
acceptance when the affected external integration needs verification, keeping each
claim within the fixture's scope. Documentation-only changes need local link/anchor
and example checks rather than model runs.

## Local process reliability

`loom_runtime_local_tests` exercises detached sessions and their children on normal
command exit, timeout, and untrappable caller death. It also checks exact and exceeded
output limits, bounded streaming under a blocked callback, timeout independence,
invalid UTF-8, and invalid configuration. Assertions check `/proc` disappearance,
including reaping, rather than merely a closed Erlang port. It also verifies the
runtime reports the process guard's own OS pid before running and that
`os_process_alive/1` reflects that pid's disappearance once reaped.
`loom_worker_tests` verifies that normal supervisor cancellation returns after the
command tree is gone and that a worker propagates output-limit failure.
These tests require Linux, readable `/proc`, a C compiler, and util-linux `setsid`.

```sh
rebar3 eunit --module=loom_runtime_local_tests,loom_worker_tests
```

No live model calls are needed for these process invariants. They do not establish
durable recovery or cleanup of remote HTTP inference. `loom_scheduler_tests` (run as
part of the full suite) covers crash-time capacity ordering: it injects a fake
process-liveness check to verify a forced-death task's capacity slot stays reserved
until that check clears, and is released anyway once
`capacity_reconcile_timeout_ms` elapses.

`loom_job_sup_tests` covers the generic one-shot job supervisor in isolation: a job
runs and reports its result, and killing the supervisor kills an in-flight job.
`loom_scheduler_tests` and `loom_review_coordinator_tests` each add a test that
kills the coordinator while a validation/review job is in flight and asserts the
job dies with it — the regression test for validation/review jobs outliving a
coordinator-crash-triggered one_for_all restart. Both avoid a synchronous full
project stop afterward; see the caveat about acceptance/repair/question coordinator
shutdown handling in [validation history](validation.md#phase-4-validationreview-job-supervision--september-13-2026).

## Durable storage

`loom_store_mnesia_tests` covers the opt-in Mnesia backend against the same
cases as `loom_store_ets_tests`, plus what specifically justifies its
existence: stopping and restarting the `mnesia` application against the same
on-disk directory (standing in for a node restart without needing one) and
asserting records, event order, and the durable id/event counter all survive
it with no collisions. Each test uses its own fresh `/tmp/loom-mnesia-*`
directory and fully stops `mnesia` first, so tests don't interfere with each
other or leave stray schema directories in the repo.

```sh
rebar3 eunit --module=loom_store_mnesia_tests,loom_store_ets_tests
```

This establishes that the backend correctly persists data across a restart of
the `mnesia` application, and that the release actually packages what it
needs (`mnesia` is included in `rebar.config`'s relx apps as `{mnesia, load}` —
loaded, not auto-started, since `loom_store_mnesia:init/0` must call
`mnesia:create_schema/1` before `mnesia` starts).

`loom_project_coordinator_tests`'s `needs_restart_reconciliation_test_`
exhaustively covers which stored projects should get a supervisor reconstructed
at boot: every non-terminal status, a `failed` project left `interrupted` by
either reconciliation reason, and (asserted false) a genuinely completed or
failed project. `loom_project_sup_sup_tests` starts a real `loom_sup`, seeds
the store directly with pre-existing project records (standing in for "this
project's data survived a restart via the durable backend"), calls
`loom_project_sup_sup:reconcile_from_store/1`, and asserts a live supervisor
appears only for the projects that need one.

```sh
rebar3 eunit --module=loom_project_coordinator_tests,loom_project_sup_sup_tests
```

Together these establish the reconciliation *logic*; they don't exercise the
real `application:ensure_all_started(loom)` boot path or genuine Mnesia disk
persistence across a full stop of every application. That combination was
checked manually rather than committed as a test: boot with `loom_store_mnesia`
against a real directory, seed a project, stop every application including
`mnesia`, reboot against the same directory, and confirm the project
reconstructs with a live supervisor. See
[validation history](validation.md#phase-4-restart-reconstruction--september-14-2026).

`loom_task_tests`'s `resumes_directly_into_persisted_status_test_` covers
`loom_task:init/1`'s resume path for every status except `running` (safe
because none of them can mutate a task's git worktree): the owner is notified
with that exact status and prior history (`execution_history`,
`validation_history`, ...) is preserved, not reset, the way it would be if a
resumed task were accidentally started fresh instead.

`loom_task_reconciliation_tests` covers the one status that does need
inspection, against real git repositories (mirroring
`loom_repository_context_tests`'s repo-fixture pattern): a clean worktree
resumes as `ready`; a new commit since `base_commit`, an uncommitted change
with no new commit, and a missing worktree directory all escalate — the
"fail closed on any uncertainty, including an inspection error" cases.

`loom_project_coordinator_tests` covers the full restart-and-reconcile flow
through a real `loom_project_sup`: a `ready` task resumes and the project
goes back to `active`; a `running` task with no worktree escalates (the
project still comes back `active`, not `failed`, since this is now a normal
single-task escalation); and `running` tasks with real clean/dirty
worktrees resume or escalate accordingly. It also re-confirms the
acceptance-enabled restart path is untouched, to catch any accidental scope
creep into that separately-treated case.

```sh
rebar3 eunit --module=loom_task_tests,loom_task_reconciliation_tests,loom_project_coordinator_tests
```

As with the boot-reconstruction check above, the real `application:ensure_all_started(loom)`
path with genuine Mnesia persistence and a real git repository was checked
manually: a `running` task with a clean worktree came back `active`/`ready`
after a full stop/reboot cycle; the same scenario with a commit made before
the simulated crash came back `active` with that task
`escalated_for_human_review`. See
[validation history](validation.md#phase-4-per-task-restart-reconciliation--september-14-2026).
