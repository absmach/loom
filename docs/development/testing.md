# Testing

Loom separates deterministic application tests, package/build checks, a bounded provider connectivity
probe, and live objective acceptance runs. See the [recorded acceptance results](live-acceptance-2026-09-09.md).

## Main verification commands

```sh
rebar3 compile
rebar3 eunit
rebar3 xref
rebar3 escriptize
rebar3 release
```

- `compile` validates all seven umbrella applications and dependency ordering.
- `eunit` runs application and wiring tests without requiring live agent services.
- `xref` detects undefined calls. It currently also reports expected unused-export warnings for public,
  behaviour, callback, and dynamically invoked functions.
- `escriptize` must bundle both `loom_cli` and `loom_tui`.
- `release` must include all seven Loom applications plus OTP dependencies.

The scheduler crash-recovery test intentionally terminates a supervised worker. EUnit prints an Erlang
error, crash, and supervisor report for that test; the suite should still end with zero failures.

## Test organization

- `apps/*/test`: unit and application-level integration tests owned by each OTP application.
- `apps/loom/test/loom_wiring_tests.erl`: top-level supervision and public API integration.
- `test/fixtures/toy_repo`: a small Git repository fixture for worktree/merge behavior.
- `test/fixtures/toy_objective.md`: the intended one-task live acceptance objective.

Tests use fake adapter modules and temporary repositories where possible. Normal `rebar3 eunit` should
not call Claude, OpenCode, Ollama, or the network.

## Client smoke checks

After `rebar3 escriptize`:

```sh
_build/default/bin/loom --help
```

After `rebar3 release`, start the node and verify:

```sh
_build/default/rel/loom/bin/loom ping
_build/default/bin/loom projects
```

`loom tui` should render interactively on a real terminal. Redirected output should produce a one-shot
snapshot instead.

## Bounded OpenCode/Ollama probe

`scripts/run_e2e.sh` verifies only that one no-tools OpenCode request can reach an Ollama-compatible
provider and return `LOOM_OK`. It does not start Loom, invoke the planner/reviewer, modify a Git
repository, or exercise the project lifecycle.

Local inference is opt-in. Set `LOOM_OLLAMA_MODEL` explicitly to an already installed, super-light
model suitable for your PC. There is no default model and no automatic download. Do not use Qwen for
this setup. Full coding acceptance uses cloud-backed Claude Code and Codex instead.

```sh
LOOM_OLLAMA_MODEL=your-tiny-model scripts/run_e2e.sh
```

The requested Phi-4 probe passed with the installed `phi4-mini` Q4_K_M model (about 2.5 GB of
weights). This is the [smallest official Ollama Phi-4 Mini quantization](https://ollama.com/library/phi4-mini/tags),
but it is not a sub-GB model. On this Linux PC, bound the entire probe with a systemd user scope:

```sh
systemd-run --user --scope --quiet \
  -p MemoryMax=4G -p MemorySwapMax=0 -p CPUQuota=200% \
  env LOOM_OLLAMA_MODEL=phi4-mini LOOM_E2E_TIMEOUT_SECONDS=60 LOOM_E2E_KEEP=1 \
  scripts/run_e2e.sh
```

This uses an already installed model and permits no downloads. A response-probe pass does not establish
coding acceptance; see the [live test report](live-acceptance-2026-09-09.md).

By default the script starts a private Ollama server at `127.0.0.1:11435` with a 2048-token context, one
loaded model, one queued/parallel request, flash attention and quantized KV cache, cloud disabled, and immediate model unload.

| Variable | Default | Effect |
| --- | --- | --- |
| `LOOM_OLLAMA_MODEL` | required | Explicitly chosen super-light model used by the probe |
| `LOOM_OLLAMA_HOST` | private `127.0.0.1:11435` | Use an existing Ollama endpoint instead of starting one |
| `LOOM_E2E_TIMEOUT_SECONDS` | `60` | OpenCode command timeout |
| `LOOM_E2E_PULL` | `0` | Set to `1` to pull a missing model |
| `LOOM_E2E_KEEP` | `0` | Set to `1` to retain temporary logs/configuration |

Do not treat success here as proof that the selected model can perform coding work.

### Experimental Phi-4 coding retest

On Linux with a systemd user session and installed `phi4-mini` weights:

```sh
python3 scripts/run_phi4_acceptance.py --timeout 180 --approve-fixture
```

This starts a private Ollama server under a 4 GiB RAM/no-swap/two-core cap and invokes the full
acceptance runner with cloud Claude planning/review. It uses a compact Bash description and a custom
Phi-4 tool template, a 2048-token context and 128-token output limit. It downloads no models and changes
no global configuration. Logs and the exact profile remain in `/tmp`; the server stops afterward.

The latest retest executed native `pwd` but then produced malformed tool calls. Validation failed with
no edits, commits or merge. This is a reproducible diagnostic profile, not passing coding acceptance;
see the [live test report](live-acceptance-2026-09-09.md#opencodephi-4-timeout-investigation-and-retest).

## Live objective acceptance

The [integration guide](agent-integrations.md) maps the new adapters and runtime fixes to their tests.
[MCP acceptance](../design/mcp-servers.md#delivery-and-acceptance-checklist) is a separate future check:
none of the current coding passes proves discovery or invocation of a Loom MCP server.

`scripts/run_live_acceptance.py` runs the actual workflow with Claude for planning/review and a
selectable coding bot. Claude Code is the default worker; Codex is the other primary acceptance target.
The packaged Loom CLI submits the objective, captures a TUI snapshot and approves the verified change.
The runner uses the release's application artifacts on a separately named Erlang node.

```sh
rebar3 escriptize
rebar3 release
python3 scripts/run_live_acceptance.py --worker claude --approve-fixture
python3 scripts/run_live_acceptance.py --worker codex --approve-fixture
python3 scripts/run_live_acceptance.py --worker antigravity --approve-fixture
python3 scripts/run_live_acceptance.py --worker mistral --approve-fixture
```

Install and authenticate the cloud CLIs first. The runner never starts Ollama or downloads a model.
It creates a scratch copy of the toy fixture and retains logs, configuration, agent selection, API
snapshots and Git evidence under `/tmp/loom-live-*`. One worker runs at a time. Claude receives a scoped
allow-list for Git commands and `sh verify.sh`; Codex receives access to the scratch repository's Git
metadata alongside its worktree sandbox. The runner enables Codex's `--approve-for-me` so protected Git
writes can go through its automatic approval review. Both retain Loom's supervised merge gate.

`--approve-fixture` permits an automated operator action only after Loom reaches its supervised approval
gate and the script verifies the exact counter/changelog contents, changed-file set, regular file modes,
clean worktree and agent commit. It checks that `main` has not advanced before approval and verifies the
merged repository and completion notification afterward. Without the flag, it stops at the gate.

Options: `--worker claude|codex|opencode|antigravity|mistral` selects the worker adapter;
`--model NAME` overrides its configured model. Planning and review use Claude's configured model.
`--timeout SECONDS` sets the overall deadline (600 by default). Alternative CLIs use their existing
provider configuration and tool policies. Configure them for cloud models for this acceptance run.
Antigravity uses its existing command permission rules; the runner does not change global settings.
The passing toy-fixture run temporarily allowed `command(git)` and `command(sh verify.sh)` in its CLI
settings; both entries were removed after the test and the original settings restored. See
[coding bot selection](../operators/running-loom.md#coding-bot-selection).
Vibe uses its `accept-edits` agent, four coding tools and a per-process `VIBE_TOOLS` allow-list for
basic reads/directory changes, Git and `sh verify.sh`. Its turn limit is 20.
Cleanup terminates
the process groups started by the test and, on Linux, leftover processes whose working directories are
inside that run's unique workspace, including planner and reviewer processes. This does not prove Loom's general cancellation/recovery behavior.
The full run counts as passing only when it writes `result.json` with `status: passed`.

Worker adapter contract tests cover all five bots without invoking their CLIs. Passing those tests does
not constitute live acceptance of Claude Code, Codex, Antigravity or Mistral Vibe.

## Before committing

At minimum:

```sh
rebar3 eunit
git diff --check
```

For application wiring, CLI/TUI packaging, configuration, or release changes, also run `rebar3
escriptize` and `rebar3 release`.
