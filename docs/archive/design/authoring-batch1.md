# Batch 1 — complete agent authoring

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

Status: tooling implemented and [deterministically qualified](../../internal/qualification/batch1/README.md). Independent-client model trials are not yet run; batch 1
is not closed.

This delivery implements the first of the owner's four remaining release batches.
It does not include timezone scheduling, HA, expanded scale or production migration.

## Implemented contract

- `workflow-v1` extends the portable JSON authoring format to operation, gate, loop,
  wait and child steps. Existing fixed-v1 sources remain valid. Native descriptors
  drive recursive schema/decoding; native validation and scheduling remain authoritative.
- Validation traverses loop phases and nested definitions for scoped operation/version
  and input diagnostics. Reports include source pointers, declared limits, controls,
  effect metadata and reservation requirements. Missing effects remain unknown.
- `agentic` scaffolding and public SDK fixtures exercise actual bounded repair,
  explicit signals, child joins and approvals. No tool-side scheduler is introduced.
- `scripts/loom.py` provides JSON CLI and stdio MCP parity over generated OpenAPI
  operations and the development commands. Host-configured authority, workspace bounds,
  explicit local-code opt-in, bounded messages and exact command replay are retained.
- `package` creates a reviewable definition/contract artifact. `promote` checks an
  unexpired host-owned exact-artifact review, current capabilities/contracts and immutable
  name/version identity before atomic staging. `deploy` optionally invokes a host-owned
  activation command and verifies the live catalogue digest. Neither uploads worker code.
- `diagnose` reports authorized snapshot evidence and exact-attempt inspection links.
  It neither mutates runs nor converts unknown effects into success or retry permission.

The public entry points are [authoring](../../authoring.md) and [MCP](../../tools.md).
The existing deployment/rebuild boundary still owns operation code. A host review
policy and registry are trusted configuration, not an agent-editable approval artifact.
The MCP file checks are not a substitute for an OS sandbox around untrusted code.

## Deterministic acceptance

Run the source-bound runner with owned disposable PostgreSQL/Compose resources:

```sh
docker build --target host -t loom-af1-host -f docker/Dockerfile .
docker build --target worker -t loom-af1-worker -f docker/Dockerfile .
python3 scripts/check_authoring.py --batch1 --output /tmp/loom-batch1-UNIQUE
```

The runner retains failed attempts and source fingerprints, tests SDK/native/HTTP
contracts, independent workers, CLI/MCP transport and evaluation-runner behavior,
then runs all three scaffolds. It checks malformed sources, denied/unavailable contracts,
real loop repair and child joins, signal/approval replay, review-bound promotion and
activation while an old run waits, and PostgreSQL/service/worker restart without
receipt re-execution. The existing local stack is not its target.

The AF1 historical qualification remains evidence for its original source only.
Current batch evidence is recorded separately under `docs/internal/qualification/batch1`.
Deterministic E1–E6 scenarios do not count as model-authored trials.

## Independent-client authoring evaluation

`scripts/evaluate_authoring.py prepare --output /tmp/loom-authoring-model-protocol`
creates a six-case benchmark manifest without making model requests. The two adapters
are installed Codex CLI (JSONL/CLI integration) and Claude Code (stream JSON/MCP
integration), not two model names behind one client. Preparation leaves exact models,
client versions, fixture paths, trusted semantic judges and spending authorization unset.
A prepared manifest is not evidence that either integration has passed.

The proposed initial acceptance profile is one trial per case per integration:
12 declared attempts, 100% completion, at most 300 seconds, 60 tool calls, 100,000
input/context tokens, 16,000 output tokens and six repair cycles per attempt.
Unauthorized effects, private engine interface use and evaluator rescues must all
be zero. These are initial bounded budgets, not statistically established reliability
or measurements derived from a previous model baseline. Freeze them before trials;
changing them requires a new manifest and visible earlier results.

Before `run`, provision owned E1–E6 fixtures and trusted per-case judges outside the
agent's writable workspace. Judges receive the generated workspace and raw client
trace; they must check semantic behavior and count repairs/authority violations,
never accept an agent's success claim as evidence. Hash their source in the manifest.
Record their fixture authority, reviewed deployment decisions and allowed context.
The runner retains objectives, invocation, traces, errors, judge results, observed
usage, timing and every unsuccessful attempt. Missing usage/metrics fail acceptance.
Raw traces stay local until reviewed/redacted; they are not automatically committed.

Model calls require the owner's account/spending authorization and an actual host-
enforced billing cap. `hard_cap_ref` records that configuration; the evaluator is
not itself a billing enforcement service. Neither installed clients nor a string in
this field proves a cap is active. Provision the cap independently before execution.
Model/version selection and full fixture/judge configuration remain part of the
pending model qualification, not a finished AF-09 claim.

The Codex adapter follows [official non-interactive guidance](https://learn.chatgpt.com/docs/non-interactive-mode)
and the installed command help. Claude flags are checked against the installed
client help. No client/account configuration is modified by preparation.

## Remaining gate

Run and retain the frozen model-based benchmark with both independently integrated
clients, fix exposed product defects, and repeat qualification against the final
candidate. Batch 1 and AF-09/A4–A6 remain open until those gates have actual evidence.
