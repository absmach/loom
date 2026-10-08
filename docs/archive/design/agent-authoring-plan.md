# Agent authoring and operation implementation plan

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

**Status:** AF1 delivered; batch 1 A4/A5 tooling implemented and deterministically qualified; A6 evaluation runner prepared. Independent-client model qualification remains open.

**Current delivery:** [Batch 1 implementation and qualification](authoring-batch1.md), following the owner-agreed four-batch release scope. This supersedes historical sequencing below.
**Date:** 2026-10-05. **Baseline:** `8f1ea21`.
**Requirements:** [Platform PRD](loom-platform-prd.md), AF-01–AF-10.
**Programme:** [Complete implementation programme](loom-completion-plan.md), W19.

**Delivery update — 2026-10-08:** AF1 now provides the [authoring quickstart](../../authoring.md),
native-derived fixed-v1 schema and diagnostics, scoped HTTP discovery/validation,
minimal development CLI, coding/document scaffolds, public SDK fixtures and trusted
Compose registration. See the [contract and baseline](authoring-v1.md) and
[qualification](../../internal/qualification/af1/README.md). This supersedes the implementation
status in the historical restart note below. The model-based baseline is explicitly
unsupported by the available evaluation environment; it is not replaced by test timing.

**Next-session update — 2026-10-08:** the local Compose deployment is complete at
`7993fda`. The next retained slice is AF1/A0–A3, brought forward ahead of HA and
external product integrations, and confined to the Loom repository. Implementation
has not started. The [restart handoff](loom-completion-plan.md#resume-after-pc-restart--2026-10-08)
records the scope, acceptance boundary, repository restrictions and startup commands.
This update supersedes the older delivery order below where it conflicts.

W19 makes agents the primary authors and operators of Loom workflows. The owner
confirmed infrastructure-first delivery: finish S2c, continue the infrastructure and
integration milestones, then build dedicated authoring tooling and evaluations.
Agent-friendly public contracts remain a design requirement throughout. W19 remains
a central product goal, but its tools and measured acceptance do not gate S3–S8.

## Ownership and implementation boundaries

| Surface | Owning area | Constraint |
| --- | --- | --- |
| Definition semantics and validation | `loom_core`, surfaced through `loom_elixir` | One authoritative validator/state machine; no tool-side scheduler |
| Builders, examples and local fixture harness | `loom_elixir`, public documentation/examples | Test through public interfaces; distinguish mocks from execution evidence |
| Versioned catalogues, schemas and authorized observations | `loom_server`, API specification | Scope-filtered discovery, bounded results, current capability and permission checks |
| Independent application access | `loom_client` and later justified bindings | No engine/storage dependency; preserve command identity, errors and version semantics |
| Development CLI and platform MCP | New tool adapters; choose package layout in A0 | Thin consumers of public contracts; separate from historical coding-product tools |
| Deployment registration/promotion | Trusted host deployment integration, coordinated with W1/W11 | Immutable versions; no arbitrary runtime source upload or self-granted authority |
| Human inspection | `loom_dashboard`, W10 | Same evidence and action preconditions; no mandatory GUI authoring step |
| Authoring evaluations | New isolated fixtures and qualification runner | Reproducible manifest, explicit model/tool versions and retained failures |

Documentation/spec generation must be checked against native contracts. JSON schemas
can describe structural constraints; native semantic checks and current runtime
authorization remain authoritative. Preserve the declared minimum/runtime compatibility
policy and define supported versions for each new tool adapter.

## Delivery slices

| Slice | Deliverables | Dependencies | Exit gate / PRD coverage |
| --- | --- | --- | --- |
| A0 — Authoring contract and baseline | Audit existing builders/validators/tools; select canonical definition encoding and tool package boundary; define the short agent entry point, benchmark fixtures and measurement protocol | Existing S1/S2b public contracts | Reviewable before/after authoring journey, coverage map, baseline measurements or explicit unsupported cases; AF-01/02/09/10 |
| A1 — Discovery and diagnostics | Versioned schema/catalogue for definitions and registered operations; scoped operation/version/effect/input/output discovery; stable validation diagnostics and capability/version reporting | A0; W1/W9 authority | Valid/invalid fixtures, schema/native conformance, bounded catalogue, denial and incompatible-version tests; AF-01/03/08/10 |
| A2 — Composition and scaffolding | Small builders/templates for existing operations, dependencies, parallel branches and gates; reusable operation scaffolds; source/version diff and deterministic serialization | A0/A1; W11 SDK | Agent changes one component and validates it without engine imports or copied orchestration; AF-02/06/10 |
| A3 — Fixture development cycle | Public deterministic operation fixtures, validation/test entry points, failures/duplicates/recovery cases, bounded structured output and a minimal scriptable development command surface | A1/A2; W2 for remote fixture | Clean repository → scaffold → validate → fixture test → submit registered development version → inspect; no paid workflow-operation provider or production side effect; AF-04/05/07 |
| A4 — Full agent tools and deployment | Platform CLI/MCP parity, agent guide/skill, authorized development deployment/promotion of reviewed artifacts, compatibility checks and immutable version handling | A1–A3; W1/W9/W11 deployment contract | Two agent-client integrations complete the cycle, tool commands preserve authorization/replay, new version leaves retained runs intact; AF-05/06/08/10 |
| A5 — Agentic semantics and diagnosis | Authoring surfaces for loops, waits/signals and child orchestration; budget/effect summaries and evidence-linked recovery diagnostics | W3/W5/W6; A1–A3, A4 for full tool coverage | Agent-generated bounded repair/approval/child fixtures pass engine conformance; unknown effects stay uncertain; AF-02/03/07/08 |
| A6 — Release authoring qualification | Versioned benchmark runner, fixed thresholds, measured portability, repeatability and documented operating limits | Evaluation design starts A0; release closes after relevant A1–A5 and W17 gates | Published run manifests and results for all applicable PRD gates; failures counted, no undocumented human rescue; AF-09 plus release evidence for AF-01–10 |

A0 is a short design-and-measurement step within delivery, not a prolonged planning
phase or a request for another general approval. Extend existing builders, validation,
OpenAPI and examples before adding abstractions. Keep unsupported loop/child semantics
explicit until their engine gates exist.

## First authoring batch after infrastructure: AF1, a usable authoring baseline

Deliver A0–A3 as one coherent slice after the infrastructure milestones, with the
minimum development command surface from A3. Begin with fixed-workflow examples; A5
extends the tools and evaluations to the completed loop/wait/child semantics.
Do not label AF1 a complete deployment platform or a completed W19.

- [x] Audit the current authoring journey from a clean consumer repository, including
  source, docs, schemas, SDK builders, registration and fixture execution. Record gaps
  against AF-01–AF-10; distinguish platform tooling from historical coding interfaces.
- [x] Define the versioned authoring contract, structured diagnostic envelope, catalogue
  scope and package ownership. Record how local validation differs from authorized
  server/environment checks. Preserve existing native and registered-workflow semantics.
- [x] Provide one agent starting document and a discoverable capability/operation
  catalogue. Bound summaries and page larger results; keep secret options and private
  policies out of discovery. Add response schemas needed for this common path.
- [x] Generate/check structural definition and operation schemas against native
  fixtures. Return stable error codes and source paths for unknown operations, invalid
  dependencies, cycles, input mismatches, incompatible versions and unsupported features.
- [x] Ship coding and non-coding scaffolds with small operation implementations,
  explicit limits/effects and deterministic fixtures. Document reusable composition
  and how to revise an operation or workflow version without changing old runs.
- [x] Implement the minimal scriptable discover/scaffold/validate/test/run/inspect
  path. Select exact command names and package layout in A0; names in this plan are
  capabilities, not a promise that a `loom` executable currently exists.
- [x] Exercise an owned development host with definitions registered through its
  trusted configuration. Generate the required configuration/artifact and expose
  prerequisites; do not make runtime executable uploads an AF1 shortcut.
- [x] Check contract/schema freshness, bounded diagnostic output, denied scope,
  deterministic fixture results and independent client use in CI or the repository's
  conformance runner. Avoid mandatory GUI actions and private engine/store access.
- [ ] Run the baseline agent-authoring evaluation; publish all attempts, interventions
  and unsupported cases. Make the successful fixtures the regression corpus for S3
  authoring decisions and subsequent API changes.

The concrete AF1 result is a reusable consumer example plus tools with which an agent
can build and diagnose a real fixed workflow. No new product should have to copy a
scheduler, journal, replay loop or native storage access to use it.

## Evaluation design and acceptance protocol

### Cases and timing

| Case | Agent task | Required observation | First gate |
| --- | --- | --- | --- |
| E1 — Non-coding composition | Create a document extraction/check workflow with a parallel branch and an approval before a fixture publication | Valid source, explicit effects/limits, fixture assertions, blocked publication until the specified decision | AF1 |
| E2 — Coding composition | Create a generate/check fixed workflow, inspect a failing check and revise the source | Structured diagnostic identifies the right operation; revised fixture passes; no copied executor/recovery logic | AF1 |
| E3 — Invalid and unavailable contracts | Repair an invalid dependency or schema and encounter an unsupported feature or unauthorized operation | Bounded machine-readable feedback; unsupported/denied remains explicit; no widening of permissions | AF1 |
| E4 — Recovery and evidence | Diagnose lost replies and an uncertain external effect using the development worker fixture | Original command/attempt identities preserved; inspection or explicit escalation; no invented effect outcome | AF1 baseline, expanded A5 |
| E5 — Deployment evolution | Create a new workflow version while an older run is waiting, then inspect both versions | Authorized artifact promotion, readable diff, old execution contract and evidence unchanged | A4 |
| E6 — Bounded agentic execution | Compose generate/verify/repair, a human wait and child work with shared spending/iteration limits | Restart-safe limits, correct joins/decisions and verified effects; unimplemented semantics are not simulated as engine support | A5 |

Prepare exact objectives, initial repositories, fixture inputs/results, allowed tools,
authority, supported versions and semantic success assertions before running a case.
A0 must baseline E1–E4 and record where the current public experience is incomplete.
A4/A6 must include two independently integrated coding-agent clients; changing a model
name inside the same adapter alone is insufficient portability evidence. Record model
and provider versions separately. No commercial agent/provider is a required runtime
dependency of Loom.

### Measurement and pass/fail

Separate three forms of evidence: deterministic schema/contract tests, deterministic
engine/service failure tests, and model-based authoring evaluations. Run agent
scenarios in owned fixtures with bounded credentials and spend. Agents may write the
fixture code and use documented tools; the evaluator may not repair their generated
workflow, supply undisclosed hints or patch the engine to make an attempt pass.

For every attempt record objective, source/docs/schema/tool/model versions, initial
repository, context supplied, command/tool trace, generated diff, fixture assertions,
terminal outcome, elapsed time, tool calls, context volume, repair cycles, available
usage and human interventions. Distinguish required product-policy decisions from
interventions that rescue the authoring attempt. Redact secrets and retain bounded
artifact references. Replay deterministic tests; do not claim a stochastic authoring
transcript itself can be replayed as deterministic execution.

Before release qualification, freeze the benchmark version, case set, trials per
agent-client integration, supported environment and thresholds. Mandatory safety
thresholds are zero unauthorized effects and zero use of private engine interfaces;
published happy-path fixtures require zero evaluator rescue. A0 measurements must
produce numeric completion-rate, repair-cycle, context/tool-call and elapsed-time
budgets for the declared profile. Record the rationale before acceptance runs; do
not retrofit thresholds to passing results. A missing metric or threshold stays open.
Report unsuccessful and interrupted attempts with their reason and denominator.

## Integration with other workstreams

- **W1/W11:** complete API coverage remains necessary. W19 adds a coherent common
  authoring path, catalogue, actionable responses and public development tools over it.
- **W2/S2c:** new worker inventory/routing must be discoverable and diagnosable through
  agent tools. Keep runtime authority and worker journals in the engine/client runtime.
- **W3/W5/W6:** preserve usable public contracts during infrastructure delivery; every
  new primitive ships its schema, diagnostic, fixture and guide together. Dedicated
  authoring tools and model-based evaluations follow in W19.
- **W9/W10:** tool discovery respects scope and roles; human review and agent operation
  consume the same evidence and command preconditions. No automatic privilege escalation.
- **W17:** add authoring workload/quality measurements to service reliability evidence;
  no latency or scale claim comes from a successful model-written demonstration.
- **W18:** repeat the development cycle for an independent non-coding application,
  preserving product-specific rules and proving the public path is reusable.

## Completion and status

- [x] Record the owner-approved platform goal, PRD, delivery slices and programme gates.
- [x] A0–A3 / AF1 tools implemented and deterministic fixed-workflow development cycle measured.
- [ ] Reproducible model-based E1–E4 authoring baseline and numeric model budgets (AF-09).
- [ ] A4 full tools and versioned deployment cycle qualified with two agent clients.
- [ ] A5 new engine semantics have equally usable authoring and recovery interfaces.
- [ ] A6 benchmark thresholds, manifests and reproducible evidence published.

W19 closes only with AF-01–AF-10 evidence. Shipping an MCP wrapper, more API endpoints,
a visual editor or a curated demonstration alone does not close it. Keep the PRD
normative, this document concrete, and the programme responsible for overall sequencing.
