# Standalone workflow acceptance — 2026-09-09

Loom completed the real objective-to-merge workflow with cloud-backed Claude Code on a disposable
repository. Codex, Mistral Vibe and Antigravity also passed. Antigravity required command permissions
and explicit worktree/tool instructions. The successful coding runs used cloud models; a bounded
OpenCode/Phi-4 Mini local test is recorded below.

| Check | Result |
| --- | --- |
| Claude Code worker + Claude planner/reviewer | **PASS**, 71 seconds |
| Codex worker + Claude planner/reviewer | **PASS**, 121 seconds |
| Five coding bot adapter contracts | **PASS**, deterministic runtimes |
| EUnit | **PASS**, 129 tests, zero failures |
| Escript and release packaging | **PASS** |
| Xref | Unused-export warnings; no undefined calls |
| Antigravity worker + Claude planner/reviewer | **PASS**, 94 seconds; temporary command rules removed afterward |
| Mistral Vibe worker + Claude planner/reviewer | **PASS**, 93 seconds |
| OpenCode/Phi-4 Mini response probe | **PASS**, returned `LOOM_OK` under a 4 GiB memory cap |
| OpenCode/Phi-4 Mini live coding | **FAIL** after retesting: native `pwd` executed, then malformed tool calls; no edits, commits or merge |

## OpenCode/Phi-4 timeout investigation and retest

The original timeout concealed both a large tool prompt and a tool-format mismatch. OpenCode 1.18.14's
native Bash definition occupied 5,309 characters even with all other tools disabled. The optional
`scripts/opencode_phi4_compact.mjs` plugin reduces that definition to 766 characters by shortening its
description; native execution, argument validation and permission checks stay in OpenCode.

The installed Ollama 0.21.0 Phi-4 template wraps function definitions differently from
[Microsoft's documented tool format](https://huggingface.co/microsoft/Phi-4-mini-instruct#input-formats)
and omits closing braces/commas in tool-call history. Phi-4 also emitted bare JSON without the opening
marker expected by [Ollama's template-derived parser](https://github.com/ollama/ollama/blob/v0.21.0/tools/template.go).
The temporary profile uses `scripts/phi4_tools.gotmpl` with flat function definitions, valid history
serialization and JSON-array tool calls. This enabled a real native Bash invocation; it did not make
Phi-4 complete the coding task.

`scripts/run_phi4_acceptance.py` reproduces the bounded test without downloads or global settings changes.
It starts a private Ollama server/model store using symlinks to the installed 2.5 GB Q4_K_M weights,
pins two physical CPU cores, caps the whole workflow at 4 GiB with no swap, and permits one inference
slot. The final profile uses 2048 context tokens, 128 output tokens, a 64-token batch and Q8 KV cache.
Planning/review remain cloud-backed Claude. Configuration, source manifest, template and memory peak
are recorded under `/tmp/loom-phi4-*`; the server is stopped in cleanup.

Retest evidence:

- `/tmp/loom-live-26erbwar/`: reduced prompt returned text commands instead of tool calls; unchanged repository.
- `/tmp/loom-live-1kxyq88d/`, profile `/tmp/loom-phi4-cgdb8ggs/`: corrected format produced a native
  `git checkout -b` call, correctly denied because the task must stay on its assigned branch. Phi-4
  then stopped. This 4096-context attempt reached the 4 GiB cap; no changes merged.
- `/tmp/loom-live-518lxe4v/`, profile `/tmp/loom-phi4-11m28kxr/`: final 2048-context retest completed
  within the original 180-second deadline. Native `pwd` succeeded in the assigned worktree, followed by
  malformed calls naming nonexistent tools such as `cat` and `sh`. Output reached the 128-token limit.
  Loom validation failed and escalated the task. No edits, commits or merge occurred. Memory peaked at
  4,150,022,144 bytes (3.87 GiB).

The result remains **failed coding acceptance**, with tool execution now demonstrated. Increasing the
deadline alone did not resolve it. The compact profile is an experimental toy-task diagnostic, not a
general OpenCode configuration. Python syntax/CLI help, JavaScript syntax and `git diff --check` passed.
Both private servers and their model runners were verified stopped. Antigravity settings still match
the original backup byte-for-byte; its temporary command rules remain removed.

```sh
python3 scripts/run_phi4_acceptance.py --timeout 180 --approve-fixture
```

## Antigravity permission fix and successful acceptance

With explicit user approval, the test added only `command(git)` and `command(sh verify.sh)` to
Antigravity's CLI allow-list. The first retest proved that Git was now allowed, but the agent chained
`git branch -a && ls -la`, which was denied because `ls` was not allowed. It also inspected the main
checkout because the task prompt did not name the assigned worktree.

The shared worker prompt now includes the assigned worktree and branch. Antigravity's adapter registers
that worktree with `--add-dir` before additional directories, and instructs the worker to use native
file tools and individual Git/verification commands. A further attempt exposed misuse of
`ArtifactMetadata` when creating a repository file; the adapter now explicitly says to omit that field
for ordinary worktree files. No additional shell commands were allowed.

The final run passed the complete workflow in 94.22 seconds: planning, coding, validation, independent
review, TUI snapshot, supervised approval, merge, and completion notification. Both fixture files were
committed on the assigned task branch; `main` was unchanged until approval. Evidence:
`/tmp/loom-live-w7yl6od5/result.json`, `worker.log`, `before-approval.json`, `tui.log`, `snapshot.json`
and the scratch repository. Base commit: `792afabbd2cf7367246d19316895f6802df543fa`; merged commit:
`af4fe6a33993769d024e8a49fa6f524b10e645cc`.

After the test, both added permission rules were removed at the user's request. The settings file was
verified byte-for-byte against `/tmp/loom-antigravity-settings-backup-6eh56mui.json`; the original
configuration was restored exactly. A future unattended run still needs appropriate command permission
rules configured for that run. The acceptance runner itself does not change global settings.

Verification: 129 EUnit tests passed, including prompt worktree/branch propagation for all five adapters
and Antigravity worktree argument ordering. Escript/release builds and `git diff --check` passed.
Failed attempts are retained at `/tmp/loom-live-qf7quwyt/` (compound command/main checkout) and
`/tmp/loom-live-uyzqojrv/` (repository file incorrectly declared as an artifact).

## Earlier Antigravity and minimal Phi-4 retest

The requested retest used the existing Antigravity cloud configuration and only `phi4-mini` for
OpenCode's local worker. Antigravity's installed model list did not offer Phi-4. Claude remained the
planner and reviewer. No model was downloaded, and no Qwen model was loaded.

Antigravity authenticated and reached the worker stage, but its first turn reported a denied
`command` action in headless mode. Although the CLI returned `status: SUCCESS`, the adapter detected
`denied_actions` and Loom marked the task failed. The scratch repository remained unchanged and nothing
merged. Evidence: `/tmp/loom-live-ibkd4gwo/worker.log` and `snapshot.json`.
Global Antigravity permissions were not changed during that earlier run.

OpenCode's no-tools response probe returned `LOOM_OK` using the installed `phi4-mini:latest`, digest
`78fad5d182a7`, Q4_K_M, about 2.5 GB of weights. This is the
[smallest official Ollama Phi-4 Mini quantization](https://ollama.com/library/phi4-mini/tags).
Evidence: `/tmp/loom-opencode-smoke.emSkzR/opencode.log` and `ollama.log`.

The full Loom fixture then used the same Phi-4 Mini model with a custom OpenCode agent, only a
restricted Bash tool, an eight-step limit, 256-token output limit, and 2048-token context. A private
Ollama server allowed one loaded model and one inference slot, disabled cloud inference, and requested
immediate model unload. A systemd user scope capped the entire test at 4 GiB RAM, zero swap and 200%
CPU (two cores' worth of CPU time). The observed memory peak was 3,500,134,400 bytes (3.26 GiB).
The runner stopped at its 180-second deadline with no worker output, no edits or commits, and no merge.
The final Ollama HTTP 500 occurred when cleanup cancelled the outstanding generation.

Full-run evidence: `/tmp/loom-live-zwcp01tg/` contains the fixture, configuration, submission and
snapshots. `/tmp/loom-phi4-acceptance/` contains the exact OpenCode configuration, local-server wrapper,
Ollama log and resource measurements. Reproduction used:

```sh
systemd-run --user --scope --unit=loom-phi4-acceptance --quiet \
  -p MemoryMax=4G -p MemorySwapMax=0 -p CPUQuota=200% \
  python3 /tmp/loom-phi4-acceptance/run.py
```

The wrapper invoked `scripts/run_live_acceptance.py --worker opencode --model ollama/phi4-mini
--timeout 180 --approve-fixture` with its temporary OpenCode configuration. These `/tmp` artifacts
are local evidence, not permanent fixtures. The passing probe establishes connectivity only; this PC
did not complete the coding task with Phi-4 Mini under the requested resource limits.

The probe originally requested Q8 KV cache without explicitly enabling flash attention; Ollama actually
allocated a 256 MiB F16 cache. `scripts/run_e2e.sh` now also enables flash attention. The full coding
test confirmed a 136 MiB Q8 cache with that setting.
The corrected response probe also passed; evidence is retained at
`/tmp/loom-opencode-smoke.k9iDYo/`. Shell syntax and `git diff --check` passed.

## Reproduce

```sh
rebar3 escriptize
rebar3 release
python3 scripts/run_live_acceptance.py --worker claude --approve-fixture
python3 scripts/run_live_acceptance.py --worker codex --approve-fixture
python3 scripts/run_live_acceptance.py --worker mistral --approve-fixture
# Requires Antigravity command permission rules first:
python3 scripts/run_live_acceptance.py --worker antigravity --approve-fixture
```

The cloud CLIs must be installed and authenticated. Each command creates its own scratch repository,
one-worker Loom node and logs under `/tmp/loom-live-*`. Models use the CLIs' configured defaults;
`--model` can select the worker model. The Claude worker reported `claude-sonnet-4-6` in its output.

The runner submits `test/fixtures/toy_objective.md` through the packaged CLI, then verifies agent
commits, validation, independent review and the TUI snapshot. Before automatic fixture approval, it
checks the exact counter and changelog, the changed paths and regular file modes, a clean worktree and
an unchanged `main`. It approves through the CLI, verifies the merged result, reruns `sh verify.sh` and
requires a delivered project-completion notification. Notification delivery uses Loom's log adapter.

Claude evidence: `/tmp/loom-live-3lj_tj4y/result.json`, `worker.log`, `before-approval.json`, `tui.log`,
`snapshot.json` and the scratch Git repository. Base commit:
`98f6cdf85d30241b026e73c97a86d1db74f763ff`; merged commit:
`a9581c77a2bcabe01bed2f4201784398bb5ae65f`.

Codex evidence: `/tmp/loom-live-qqbyqbib/result.json` and accompanying logs/snapshots. Base commit:
`f35171baf8a168b3e214eabf8a45c7c9a98d1c62`; merged commit:
`e9d9a0b736d99e6cf80997e224221cd1a4351adf`. The worker used the configured cloud model, `gpt-6-astra`.

Mistral Vibe evidence: `/tmp/loom-live-600yxyvc/result.json` and accompanying logs/snapshots. Base commit:
`978c5fbef5ba2f81f8e59b591f76729793f37989`; merged commit:
`5a247436c66e5ff14f7e213fc2a291d1247b9ca7`. It used the installed CLI's default Mistral cloud provider with the
`accept-edits` agent, four coding tools, a 20-turn limit and per-process command permissions. Earlier
attempts exposed missing `cd` and `xxd` permissions in the fixture configuration; the runner now includes
normal read commands. Vibe's structured approval-denial callbacks are recognized as worker failures.

Earlier Antigravity evidence: `/tmp/loom-live-fz1qh2cj/worker.log`. Authentication and cloud generation worked,
but the CLI denied a `command` action in headless mode and returned `status: SUCCESS` with an empty
response and `denied_actions`. Loom's review escalated the task; no changes merged. The adapter now
treats nonempty `denied_actions` as an error even when the process reports success. Completing this
provider's live acceptance required command allow-rules in its existing settings. See
[Antigravity permissions](https://antigravity.google/docs/cli/permissions/).

Automatic approval review rejected a proposed per-process Antigravity settings wrapper because its
host filesystem access was too broad. That wrapper was not executed or added to the runner; the live
test above used the CLI's existing permissions. A later proposal to persist the two command rules was
also rejected until the user explicitly approved their scope. The approved rules were applied for the
successful test, then removed as requested; no permission change remains.

## Failures encountered

- One-shot process stdin remained open, leaving agents waiting for piped input. The runtime now gives
  them EOF; task input remains in arguments/environment.
- Inherited `PWD` could make OpenCode choose Loom's directory instead of the task worktree. The runtime
  now sets `PWD` from the supplied working directory.
- The TUI crashed when truncation inserted a Unicode ellipsis. Rendering and sanitization now accept
  Unicode character data. A regression also covers Unicode task titles.
- The acceptance checker initially required a changelog final newline that the objective did not require.
  It now permits either final-newline form while checking the exact sentence.

- Codex initially edited and validated the files but its sandbox denied Git's `index.lock` write. Loom's
  review escalated the uncommitted work; nothing merged. The runner now enables Codex's automatic
  approval review (`--approve-for-me`) while retaining the workspace sandbox. The adapter avoids
  combining that flag with `--sandbox`, which the installed CLI rejects.

Earlier local model experiments were stopped because they exceeded the PC resource constraint; they
produced no complete acceptance pass. The acceptance runner no longer starts Ollama or downloads models.
The optional connectivity probe requires an explicitly chosen super-light model, with no default.

This proves the initial standalone workflow on one small task. It does not prove autonomous replanning,
MCP communication, recovery after restart, reliable descendant termination, general coding quality or
live support for every provider. Those remain separate implementation-plan items. Logs in `/tmp` are
local evidence and may be removed by system cleanup.
