# Loom Code

Loom Code is an **Elixir application built on the Loom Elixir SDK**. It owns Git
workspaces, coding agents, validation, review and publication. Loom's Erlang engine
owns scheduling, task state, capacity, persistence, approval gates and events.
There is no private coding scheduler, task state machine or database.

Optional live activity uses the SDK's [execution activity contract](../loom_elixir/README.md#execution-activity).
Supply a host `:activity` redactor in the instance options and grant native
`:activity_append` authority. Validation commands forward complete bounded output
lines synchronously through that redactor. The CLI agent emits stage start/end
labels and provider-specific public session/turn/step/tool/message labels, with
provider and configured-model metadata. It never publishes raw provider JSON,
message text, reasoning items, tool arguments or raw tool output. Unknown provider
events are ignored; this is not a raw transcript or complete provider-event coverage. Custom agent
adapters receive the injected activity callback in their options and own their
public-field selection. A process callback error stops forwarding and appears as
`activity_error` on the process result; it does not change the command exit status.
CLI failures return only the process reason/exit status, never captured stdout or
stderr. Provider JSON uses separately bounded framing (up to 64 KiB) before safe
field selection; plain validation logs remain limited to 2048 bytes per line.
The process output cap remains 64 KiB total, and native activity limits are unchanged.

Qualified [historical CLI span mappings](../../docs/archive/design/provider-spans.md) additionally
retain Codex/Claude tool calls and OpenCode tool snapshots through `Loom.Span`.
Claude model-message intervals are available with trusted
`extra_args: ["--include-partial-messages"]`; this optional output consumes the
existing process-output budget. Codex/Claude timings are labeled **Observed CLI
interval** and include delivery/buffering. OpenCode timings use explicit producer
endpoints. Missing starts/finishes are never inferred from process completion.
Opaque invocation-local IDs and fixed labels keep provider IDs and payloads out
of spans. Capture remains host-redacted, bounded and independent of verified usage.
Mistral, Antigravity and custom commands have no automatic span mapping.

Classified events also carry the dashboard's optional
[historical structured activity metadata](../../docs/archive/design/model-activity.md).
Codex CLI completion reports allowlist bounded input, cached-input, output and
reasoning-output token counts. [historical Claude CLI reports](../../docs/archive/design/claude-token-reporting.md)
use bounded final `modelUsage` totals including subagents, with cache-inclusive
input and separate cache-read/write counts. [historical OpenCode CLI reports](../../docs/archive/design/opencode-token-reporting.md)
provide individual step counters, including cache-inclusive input and separate
reasoning output. They cannot establish whole-attempt/subagent coverage, so retained
absolute usage stays unknown. Missing dimensions and crash totals stay unknown;
Mistral, Antigravity and custom commands currently leave usage unknown.
Reports remain visible even if the CLI subsequently fails. These are individual,
unverified activity records, not durable totals, cost estimates or budget receipts.
Only host-verified budget evidence settles a charge. The model label is the
configured value; it does not assert which model the provider actually used.
[historical Reported model attribution](../../docs/archive/design/model-attribution.md) separately
allowlists up to eight model identities from supported Claude invocation results.
Unknown/oversized attribution does not discard valid token counts. Other providers
keep unknown attribution; this rolling evidence does not survive activity expiry.

The adapter also submits one [historical absolute retained report](../../docs/archive/design/attempt-measurements.md)
through `Loom.Measurements.report/2`, independently of activity capture. Grant
`:report_measurements` in the host policy. Multiple terminal reports/turns or an
incomplete stream make coverage unknown rather than increasing totals. Non-agent
stages declare non-applicability to the configured agent token contract; custom
agents must report their own counters. No token price or verified charge is inferred.

```mermaid
flowchart LR
    Host[Host application] --> SDK[Loom Elixir SDK]
    SDK --> Engine[Loom engine · Erlang · PostgreSQL]
    Engine --> Operations[Loom Code operations · Elixir]
    Operations --> Git[Git worktrees]
    Operations --> Agents[Pluggable coding agents]
    Engine --> Dashboard[Loom Dashboard]
```

For setup and daily use, start with [Coding workflows](../../docs/coding-workflows.md)
and [Agent adapters](../../docs/coding-workflows.md#agent-adapters). This page covers the detailed product contracts.

## Use from an Elixir host

Add `{:loom_code, path: "../loom/packages/loom_code"}` to dependencies. Requires
Elixir 1.17+, OTP 27+, Git, Linux and a C compiler for the process cleanup helper.
The generic SDK does **not** require that helper or a C compiler.

```elixir
children = [
  {Loom.Code,
   id: "my-coding-instance",
   name: MyApp.Coding,
   storage: {:postgres, pool},
   authorization: %{module: MyApp.CodePolicy, options: %{}},
   coding: %{
     repositories: %{
       "backend" => %{
         path: "/srv/repos/backend",
         base_ref: "main",
         checks: [{"mix", ["test"]}],
         evaluation_lockfiles: ["mix.lock"] # optional candidate dependency evidence
       }
     },
     workspace_root: "/srv/loom-code/worktrees",
     timeout_ms: 300_000,
     receipt_key: receipt_key, # stable secret bytes loaded by the host, at least 32 bytes
     agent: %{
       module: Loom.Code.CLIAgent,
       options: %{provider: :codex}
     }
   }}
]
```

`receipt_key` above must come from private host storage and remain stable across
restarts. Omitting it generates a new key, suitable only for disposable use where
old operation receipts do not need to remain verifiable.

Start a migrated runtime pool with `Loom.Postgres.start_pool/2`, then add those children to the host supervisor. Alternatively, configure
`:loom_code, :instances` with the same option lists and let `Loom.Code.Application`
supervise them. Choose one supervision path for each persistent instance ID.
Choose `storage: {:postgres, pool}` explicitly for durable runs, or `storage: :ets`
for ephemeral tests. The host migrates PostgreSQL and owns the runtime pool;
Mnesia is no longer a runtime dependency.

The host implements `Loom.Authorization` and constructs authenticated context.
Its `scope.resource` must be the configured repository ID. The host must authorize
repository access and each action, including current execution/completion rights.
For approval it must verify its own receipt against the exact gate, candidate,
evidence, policy version and actor; an arbitrary nonempty receipt is insufficient.
Loom Code additionally enforces its workflow shape and authenticates operation
results using an instance-local HMAC key. A client cannot remove the approval gate
by submitting a custom graph directly through the SDK.

```elixir
{:ok, %{workflow_id: id}} =
  Loom.Code.submit(MyApp.Coding, trusted_context, "request-123", "backend",
    "Add pagination to the results page", max_rounds: 2)

{:ok, snapshot} = Loom.get(MyApp.Coding, trusted_context, id)
# Once snapshot.status == :waiting_for_approval:
{:ok, decision} = Loom.Workflow.decision(snapshot, "approval", "decision-123",
  :approve, verified_host_receipt)
Loom.decide_gate(MyApp.Coding, trusted_context, decision)
```

Queries, cancellation, subscriptions and the existing dashboard all use the same
SDK and instance. There is no coding-specific query API to maintain.

## Workflow and Git behavior

1. Create a detached worktree at the configured base revision.
2. Ask the agent for a bounded plan.
3. Code, run host-configured validation commands, and review the resulting tree.
4. Repeat explicit code/validation/review steps up to `max_rounds` (1–5). Once
   approved, later rounds carry the approved evidence forward without agent calls.
   Version-2 workflows declare native repair guards. Signed reviews fingerprint the
   validated tree and validation pass/fail vector plus approval. A repeated tree or
   unchanged progress stops another repair; admissions remain counted across recovery.
5. Create a candidate commit only after validation and review pass. Reviewer edits
   invalidate that round. Exhausted repairs fail the workflow.
6. Wait for a host-authorized decision bound to the exact candidate and evidence.
7. Publish that commit to `refs/heads/loom-code/<workflow-id>` using create-only
   Git compare-and-swap. The application never advances the host's main branch.

Publication creates a local branch; opening a PR, pushing and merging into a shared
branch belong to separately authorized integrations. Worktrees and Git objects are
retained for inspection. Existing worktree paths and branch collisions fail closed;
there is no automatic destructive cleanup. Run up to four configured validation
commands, using executable/argv pairs; shell syntax requires an explicit host-owned
shell invocation. Objective text is limited to 8192 bytes, plans and review feedback
to 1024 bytes each, and process output to 64 KiB. Snapshots contain bounded evidence.

## Agents and process cleanup

Implement `Loom.Code.Agent.execute/3` to use another agent or service. Plan returns
`{:ok, %{"plan" => text}}`; code returns `{:ok, json_map}`; review returns
`{:ok, %{"approved" => boolean, "feedback" => text}}`. Errors are uncertain because
an agent may have written files or incurred charges before reporting failure.

`Loom.Code.CLIAgent` contains provider command profiles for Codex, Claude, OpenCode,
Mistral Vibe and Antigravity, plus `:command` for custom tools. Final responses must
follow the JSON contract. Set `:command`, `:extra_args`, `:model` and `:env` in trusted
host configuration as needed. Codex uses JSONL, Claude uses verbose `stream-json`,
OpenCode uses `run --format json`, Vibe uses `--output streaming`, and Antigravity
uses `stream-json`. Named provider profiles accept only their own final response
shapes; Codex/Claude/OpenCode also require their completion marker. Partial streams,
reported failures and an invalid final response cannot reuse an earlier valid
message as a successful result. Custom commands retain their direct JSON contract.

All five profiles have offline process-contract tests. Codex CLI 0.153.4 also
passed a live three-stage workflow using a ChatGPT login; see the
[D2 qualification matrix](../../docs/archive/d2-qualification.md). Other providers
and versions are not claimed as live-qualified. To repeat the opt-in live check:

```sh
mix run scripts/qualify_d2_cli.exs --codex-chatgpt
```

This runs the local CLI three times in a disposable repository, using its existing
ChatGPT login and account quota. It rejects API-key login, removes API-key variables
from the fixture process, ignores user configuration overrides and uses ephemeral
CLI sessions. It never calls an LLM API directly. The fixture stops at host approval
and retains its temporary repository and a sanitized JSON summary. It does not
approve, publish or push. Ordinary `mix test` never invokes live models.

The small C process guard remains intentionally: it reaps descendants even if the
BEAM owner or VM dies, including detached children. The application/runtime logic
is Elixir. The guard is Linux process cleanup, not isolation from malicious code.

## Effect and recovery semantics

Every coding stage is registered as `:uncertain_mutation`, including agent calls
that may bill or write. Loom flushes the exact attempt envelope to PostgreSQL before
invoking it. Completion verifies identity, output bounds, current host authority
and the application receipt. An exception, invalid result, revoked completion
permission, timeout or cancellation during an effect suspends the workflow.

Recovery preserves evidence and suspends unfinished workflows; it never reruns an
ambiguous effect. Inspect the worktree, candidate and provider activity before
starting a new, explicitly identified workflow. Generic atomic state/event/receipt
commits, verified continuation and durable budget accounting are implemented. Loom
Code does not yet supply a product-specific reconciler for uncertain coding stages;
viewing Git evidence does not itself certify their outcome or authorize continuation.
Multi-node fencing remains separate work. This is not an exactly-once execution claim.
The SIGKILL test qualifies PostgreSQL recovery, not power-loss or node-loss
survival. ETS provides no crash durability.

## Migration from the compatibility runner

This replaces the mixed-language package. Its 69 Erlang modules, private records,
scheduler/store and legacy RPC CLI/TUI/MCP transports have been removed. Existing
compatibility-runner tables are left untouched but are not interpreted or resumed
by the new application. Back up/archive those runs and choose a fresh Loom instance
namespace; no automatic legacy-data migration is provided.

The old dynamic multi-task planner, interactive questions and post-merge acceptance
loop are not exposed in this fixed-workflow application. Future interfaces and
workflow capabilities must use the central SDK/protocol instead of recreating a
second orchestration engine. The former implementation is available in Git history
at `b7192c3`. Run `mix clean` for existing dev/test builds and `MIX_ENV=prod mix clean`
for existing production builds when upgrading, so obsolete Erlang BEAM files cannot enter a new release.

## Build and test

```sh
cd packages/loom_code
mix test
mix format --check-formatted mix.exs 'lib/**/*.ex' 'test/**/*.exs'
MIX_ENV=prod mix release
```

Tests use real temporary Git repositories and deterministic agents, including a
repair, approval rejection/tampering, branch publication, interrupted effects,
process-tree cleanup and abrupt-VM PostgreSQL recovery. No paid agents are invoked.
The root Rebar project builds only the generic Erlang library.


The native [historical repair progress contract](../../docs/archive/design/repair-progress.md)
uses a conservative validation/approval metric; it does not infer semantic progress
from model feedback. Workflow/policy/operation registrations are version 2. Existing
version-1 runs remain readable and require their original compatible deployment for
recovery; there is no implicit registration migration. The canonical submission policy
rejects graphs with repair guards removed, just as it rejects a missing approval gate.

## Candidate patch downloads

`Loom.Code.Artifacts.patch(instance, context, target, repositories)` exports a
completed version-2 candidate/publish attempt as a complete Git binary-capable patch,
with exact size and SHA-256 for the shared dashboard artifact catalog. The host must
authorize source access and own the download route; native access is rechecked before
and after extraction. A two-second/256 KiB bound rejects incomplete exports, and
publicly omitted output cannot be bypassed. No approval, publication or archival is
performed. Git repositories must be retained separately from native backups.

See [historical candidate patch export](../../docs/archive/design/candidate-patch-export.md)
for integration, supported formats and a deterministic CLI check that retains sample
patches. The non-coding demo does not automatically gain a coding download route.

## Dashboard product evidence

Validation output also retains [historical evaluation provenance](../../docs/archive/design/evaluation-provenance.md):
the configured-check fingerprint, tree recorded after validation, original attempt
and timestamp. Candidate handoff preserves it, repairs record new executions, and
inspection never reruns checks. Legacy results show unknown provenance. The fingerprint
does not establish installed tool or dependency versions.

Validation also records a partial [historical environment inventory](../../docs/archive/design/evaluation-environment.md)
before checks: Erlang/OTP, Elixir, the loaded Loom Code package version and Git's
reported version when available. Inspection preserves these recorded values through
repairs and candidate handoff. Optional [dependency/image evidence](../../docs/archive/design/evaluation-dependencies.md)
adds up to three selected root lockfile blob identities from the recorded candidate
tree after checks, plus a host-declared `evaluation_image_digest` (`sha256:` and 64
lowercase hex digits). These do not prove installed dependencies or a running image.
Missing or unrecorded components remain unknown; inventories stay partial.

The shared dashboard's **Compare evaluations** can compare a selected candidate or
`validate-2` against `validate-1`. Matching configured checks with a failed → passed
outcome show Improved and the different tree fingerprints. Comparing a candidate
with the validation it carries shows Same recorded evaluation. Unknown provenance
or changed evaluator versions or recorded dependency/image evidence do not produce
improvement/regression claims.

`Loom.Code.Inspection.fetch(instance, context, target, repositories)` projects an
exact authorized version-2 attempt into the dashboard's bounded facts/checks/text/diff
contract. `target` contains `workflow_id`, `step_id`, `attempt_id`; `repositories` is
host-owned, for example `%{"backend" => %{path: "/srv/repos/backend"}}`. Call it only
after authorizing product source/artifact disclosure in `attempt_inspection/2`.
Never construct repository paths from browser parameters or agent output.

The view contains recorded base/tree/candidate/branch facts, validation results,
review feedback and a diff of immutable recorded Git objects. Inspection does not
stage, execute checks, call agents, approve or publish. Working-file edits cannot
retarget the diff. Git extraction is limited to one second, 8 KiB and 200 lines;
partial content is marked. External diff/textconv helpers and replacement objects
are disabled. This slice supports the configured ordinary repository's `.git`
directory; missing objects or unsupported layouts leave the diff unavailable.
Other recorded evidence remains visible. Unknown validation is never shown as passed.

Use host-owned immutable caching when extraction cannot meet the dashboard refresh
budget, and recheck product/native access when serving it. The dashboard package has
no dependency on Loom Code. From the repository root, run
`python3 scripts/check_code_inspection.py` to qualify both coding and non-coding
workflows against the shared renderer with real temporary Git and no model calls.
See the [historical inspection contract](../../docs/archive/design/product-inspection.md).
