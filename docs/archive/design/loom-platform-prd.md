# Loom platform product requirements

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

**Status:** Accepted product direction; implementation and qualification tracked separately.
**Priority:** Foundational product goal, requested by the owner on 2026-10-05.
**Roadmap:** [Complete implementation programme](loom-completion-plan.md), W19.
**Delivery plan:** [Agent authoring and operation](agent-authoring-plan.md).

This is the platform PRD. [Product architecture](loom-product.md) owns architectural
boundaries; the [coding product requirements](product-requirements.md) describe a
specialized consumer and historical requirements. This document does not claim that
planned tooling, dynamic loops or deployment interfaces already exist.

## Product thesis

**AI agents are Loom's primary workflow authors and operators. Making workflows
maximally easy for agents to create, validate, test, deploy, operate and evolve is
one of Loom's central and most important goals.** Execution reliability and agent
usability are joint release requirements. An endpoint catalogue or a successful
human-written demonstration alone satisfies neither the authoring goal nor its gate.

Loom is the reusable infrastructure for applications such as Atomic and other
agentic services. A coding agent should translate an application objective into
small workflow definitions and product operations while Loom supplies durable state,
dependency management, recovery, limits, approvals and execution evidence. Agents
should also be able to diagnose and operate those workflows within delegated authority.

Humans define objectives, own product policies, review changes and evidence, resolve
ambiguity, and approve actions when required. The dashboard supports that oversight.
Routine authoring and operation must be possible through documented code and tool
contracts without a mandatory visual-editor step, browser automation or private
engine knowledge. Human-readable code, documentation and explanations remain useful
to both agents and reviewers.

## Users and jobs

| User | Job | Success |
| --- | --- | --- |
| Coding agent in an application repository | Create or modify a workflow and its product operations | Small reviewable change, validated definition, fixture evidence and a versioned deployment artifact |
| Application/runtime agent | Submit work, observe progress, answer supported signals and request permitted actions | Typed or schema-described commands, stable identities, bounded observations and clear outcomes |
| Operations agent | Diagnose waits/failures/unknown effects and propose or perform authorized recovery | Evidence-linked diagnosis and current action preconditions; no guessed outcomes or invented retries |
| Human owner/reviewer | Specify intent, delegate authority, inspect changes and resolve decisions | Understandable workflow diff, effect/budget summary, evidence and explicit approval scope |
| Platform integrator | Supply business operations, authentication and policy once | Reusable adapters and contracts without copying Loom's scheduler or recovery logic |

## Desired development cycle

1. **Discover:** learn the installed service/SDK versions, available workflow and
   operation versions, schemas, permissions and supported capabilities from a small
   entry point. Retrieve deeper material only for the task at hand.
2. **Create:** scaffold a working example, compose operations and dependencies, and
   state effects, input/output contracts, limits and required decisions. Keep the
   definition and operation source in ordinary version control.
3. **Validate:** receive local structural and semantic diagnostics before execution,
   then separately check environment compatibility and current deployment authority.
4. **Test:** exercise deterministic fixtures for success, denial, failure, recovery
   and limits. Distinguish simulated results from real execution evidence.
5. **Review and deploy:** inspect a definition/version diff and effect summary; use
   the application's authorized build/deployment path to register immutable versions.
6. **Run and observe:** submit with a stable command identity; obtain bounded status,
   events, artifacts and evidence references through documented tools.
7. **Diagnose and revise:** locate the failing step or unsatisfied precondition,
   make a targeted source change, rerun fixtures and deploy a new version while
   preserving retained runs and their original execution contracts.

For example, an agent asked to build document extraction and review should discover
registered parsing and checking operations, scaffold their composition, test success
and a failed check, add an approval before publication, and produce a deployable
change. The application supplies what counts as a valid document and who can approve
publication. Loom supplies the orchestration. A generate/verify/repair version of
this story becomes a release fixture when bounded loop semantics are delivered.

## Required product properties

The following requirements are normative targets. Their IDs are used in W19's plan.

### AF-01 — A small, discoverable entry point

Provide a versioned agent quickstart and capability manifest that direct the agent
to a task-specific subset of the SDK, CLI or tools. The common path must not require
reading every endpoint or the Erlang implementation. Keep advanced controls available
through progressive discovery. Indicate unsupported features, version requirements
and unavailable permissions explicitly; capability discovery never grants authority.

### AF-02 — Workflows as composable, reviewable source

Use a documented, serializable workflow contract and ergonomic builders over the
same native semantics. Definitions must be deterministic to validate and diff;
operation implementations remain ordinary application code. Name and version reusable
components, declare their inputs/outputs, and make dependencies and limits explicit.
Agents must be able to change one component without reproducing an entire orchestration
system. Shared-service and embedded authoring must preserve equivalent execution meaning.

Prefer familiar constructs and small examples. Convenience must not hide billable
calls, mutations, unbounded loops or retries. New loop/child/wait constructs need the
same authoring contract and test affordances as existing operations and gates.
Language-neutral schemas are required; the first polished SDK remains Elixir. Select
additional language bindings from measured integration needs and conformance evidence.

### AF-03 — Schemas and diagnostics an agent can act on

Describe workflow definitions, operations, commands, relevant responses and examples
with versioned machine-readable schemas. Derive or check them against implementation
so documentation and generated bindings cannot silently drift.

Validation must return stable codes, source/field paths, violated constraints and
bounded explanations. Distinguish malformed definitions, unsupported capabilities,
incompatible versions, denied authority, stale evidence, admission limits and uncertain
execution. Diagnostic suggestions must preserve current authority and execution limits.
Sensitive inputs, credentials and private policy details must stay out of diagnostics.
Local validation cannot certify provider behavior or replace current runtime checks.

### AF-04 — Fast, faithful local feedback

Provide a scaffold and deterministic fixture harness through public interfaces.
An agent can validate and test a workflow without a paid model call, production
credential or production write. Mocked operations and simulated outcomes must be
clearly identified. Provide controlled time/failure inputs where supported and tests
for recovery, duplicate delivery, exhausted bounds and approvals.

A local simulation proves its declared fixture scope. Real service/storage/worker
conformance remains a separate gate. Product operations must still be testable with
host-provided receipt verification and effect fixtures; Loom must not fabricate proof
that an external effect completed or was cancelled.

### AF-05 — A complete tool-accessible development cycle

Provide scriptable commands with structured output and documented exit/error behavior
for discovery, scaffolding, validation, fixture testing, run submission and inspection.
Offer an MCP adapter for supported operations over the same public contracts. Coding
agents may also use the SDK or HTTP directly; no particular model vendor or agent
client is required. Tool descriptions must make scope, side effects, required inputs
and replay behavior legible. Separate observations from mutations in tool discovery.

Bundle an agent guide/skill with executable examples and version compatibility checks.
Installation must target the selected project/environment explicitly and preserve its
existing instructions and credentials. The planned platform tooling is distinct from
Loom Code's historical worker/planner MCP interface.

### AF-06 — Controlled versioning and deployment

Agents must produce reviewable artifacts with pinned definition/operation versions,
compatibility information and a change summary. Design registration/deployment around
the host's trusted build and promotion boundary. An authoring tool does not grant
permission to upload and execute arbitrary source through the runtime API.

Existing HTTP runs select registered workflow versions; preserve that contract until
an explicit deployment design and acceptance suite extend it. Publishing a new version
must not change running or retained workflows. Rollback must describe treatment of
future submissions and retained runs; replay preserves their original identities.

### AF-07 — Evidence-driven operation and repair

Expose concise run/step summaries, bounded events, typed error categories, evidence
references and documented recovery preconditions. Agents must be able to find why work
is waiting, denied, failed or uncertain without scraping a dashboard or unbounded logs.
Show known facts separately from hypotheses and unknowns.

Any suggested next action is a proposal against a particular observation/revision.
Mutation rechecks current authority and evidence. Duplicate delivery retains command
identity. Unknown effects require inspection/reconciliation, and retry safety cannot
be inferred from a model's confidence or from a timeout alone.

### AF-08 — Explicit authority and human oversight

Agents use scoped identities and the same authorization, budgets, approval gates and
fences as other callers. Intent expressed in generated source cannot raise its own
permissions or spending limits. Descriptions, retrieved documents and operation output
are data; embedded instructions cannot authorize actions.

Humans and authorized product policies determine when approval is needed. The platform
must retain decision/evidence binding and make the proposed effect understandable.
Agent-first does not imply unrestricted autonomy or require a human approval for every
routine operation. Host policy controls the boundary.

### AF-09 — Measured authoring quality

Release fixtures must test the agent's experience as well as engine correctness.
Start a supported coding agent from a clean consumer repository with the published
entry point, supplied objective and declared tools/credentials. It must create,
validate, test, exercise and revise workflows without private engine APIs, manual
workflow-file edits by the evaluator, or undocumented repair instructions.

Keep deterministic contract/conformance tests separate from model-based authoring
evaluations. Record exact code/docs/tool/model versions, prompts, initial state,
allowed context, commands, artifacts, intervention count, validation repair cycles,
tool calls, context volume, elapsed time and available model usage. Include failures
and incomplete runs in the denominator. A stochastic demonstration is not a durability
proof, and a hand-authored example is not an agent-authoring evaluation.

### AF-10 — Documentation is part of the interface

Publish one authoritative starting point, compact task guides and runnable examples
with explicit versions and prerequisites. Distinguish current capabilities from
proposals and historical interfaces. Examples, schemas, CLI help and tool descriptions
must agree on semantics. Documentation freshness and generated-contract checks belong
in the feature's acceptance suite, not a later cleanup phase.

## Acceptance and release gates

**Foundational acceptance criterion:** a coding agent given Loom's published entry
point and a bounded workflow objective can produce, validate and exercise a working
workflow without understanding the engine internals.

| Gate | Required evidence |
| --- | --- |
| Authoring baseline | Agent creates coding and non-coding fixed workflows, repairs an invalid dependency/schema, and runs deterministic fixtures through public interfaces |
| Development cycle | Agent creates a versioned artifact, uses an authorized development deployment, submits/inspects it and proposes a revision without changing a retained run |
| Agentic semantics | Once W3/W5/W6 land, agent composes bounded generate/verify/repair, a human wait and a child workflow with explicit shared limits; failures retain the engine's guarantees |
| Operational use | Agent diagnoses denied admission, failed execution and an unknown effect; it uses permitted recovery or reports the missing evidence without inventing a retry |
| Portability and oversight | Same fixtures work with two independently integrated coding-agent clients; human reviewer can inspect source diff, effects, limits and evidence without replaying the authoring conversation |

W19 establishes the versioned benchmark and fixed thresholds before release runs.
Initial mandatory goals are zero unauthorized effects, zero hidden engine/API
shortcuts and zero evaluator interventions for the published happy-path fixtures.
Baseline measurements determine explicit completion/repair/context/time budgets;
missing measurements or unspecified thresholds cannot count as passing. Changing a
threshold requires a recorded reason and rerunning affected cases, not dropping a
failed attempt. Human decisions required by a fixture's declared product policy are
recorded separately from evaluator interventions that rescue authoring.

## Current baseline and priorities

As of commit `8f1ea21`, Loom has an Elixir workflow builder, native validation,
public APIs, deterministic examples, an independent HTTP client, 57 HTTP routes,
a supervised remote worker runtime and qualified PostgreSQL recovery profiles.
The service runs trusted registered fixed workflows. Those are the foundation for
agent authoring; they do not establish the AF-01–AF-10 acceptance gates.

A coherent agent quickstart, operation/definition discovery contracts, complete
machine-readable authoring feedback, a platform development CLI/MCP interface,
versioned deployment experience and repeatable agent-authoring evaluations remain
target work. Dynamic loops and advanced execution/accounting/fencing remain separate
engine workstreams, delivered first through public SDK/API contracts.

The owner-confirmed sequence is infrastructure first: finish S2c, continue the
infrastructure and integration milestones, then implement W19 dedicated authoring
tooling and measured evaluations. Agent-friendly schemas, diagnostics and public
contracts remain requirements during infrastructure delivery. W19 acceptance gates
qualify the later authoring release and full programme completion; they do not gate
the S6 infrastructure release or S7 Atomic cutover. This sequencing preserves the
central product goal. The [delivery plan](agent-authoring-plan.md) assigns the slices.

## Non-goals and success boundary

This goal does not require a built-in LLM, a single agent vendor, autonomous product
requirements discovery, a prompt-only workflow representation, every language SDK
at once or unrestricted runtime code uploads. Ordinary deterministic workflows remain
supported. A workflow author's convenience cannot weaken recovery or effect evidence.

Success is demonstrated reusable orchestration plus a measured, low-friction agent
development cycle. Atomic is an important consumer; coding and non-coding acceptance
in a second independent application must show the same public contracts work beyond it.


### Infrastructure delivery update — S2c/S3 and S4

The [S2c/S3 profile](s2c-s3-delivery.md) implements the bounded execution primitives
needed before dedicated agent-authoring tools: loop/wait/child builders, stable-call
usage, resource fencing, worker observations and optional tracing. Its API inventory
was 67 HTTP operations. [S4](s4-runtime-admission.md) adds named remote pools,
weighted admission, durable Airlock session and gateway integration, and bounded
maintenance with overlap prevention, bringing the catalogue to 73 operations.
These contracts support agent-authored workflows, while
scaffolding, CLI/MCP, fixture-development tooling and measured authoring evaluations
remain W19. Infrastructure-first sequencing and agent-first product goals both stand.

### Infrastructure delivery update — S5

Storage lifecycle is infrastructure that every agentic service needs. The S5
contracts provide verified archives, scoped archived reads, quota-aware retention,
resumable historical usage imports, corrections with provenance, and controlled
restore against independent external evidence. Public native SDK, independent client,
HTTP/OpenAPI and operator observations ship together; there are now 91 HTTP operations.

Agent operators must preserve command IDs, inspect preview digests and revisions,
and leave unknown effects/charges unresolved. They must never infer that a timeout,
a restored database, or an absent workflow means an external effect did not occur.
The original S5 restore profile required a settled checkpoint and independent
authority. S6 below extends active-checkpoint closeout and identity expiry; HA
remains a later gate. The [S5 record](s5-storage-lifecycle.md) defines these limits.
Dedicated W19 tooling and measured authoring follow the infrastructure sequence.

### Infrastructure delivery update — S6

Operational contracts must remain easy for application agents to discover and safe
to retry. Schema 14 adds explicit active-checkpoint settlement, permanent namespace
retirement with safe identity expiry, resumable archive cleanup, durable service
drain/readiness and rotatable scoped credentials. Native SDK, independent client,
strict OpenAPI and reviewed operator controls ship together: 102 HTTP operations,
including 27 lifecycle contracts and two unauthenticated minimal health probes.

Recovery is evidence-driven closeout: the interrupted workflow becomes cancelled,
verified effects and charges remain, and new execution requires a new authorized
submission. An agent must never interpret a transport timeout as evidence that an
effect failed. Permanent namespace retirement survives engine rollback. Financial
history and independent tombstones remain intentionally retained.

The single-owner envelope is qualified using two applications, eight submitters,
1,024 historical calls and a predeclared 60-second traffic profile, plus actual
active-database rollback, cold release/worker recovery and compatibility gates.
See [S6](s6-service-release.md) and the [operations runbook](../../service-operations.md)
for measurements and bounds. This is not HA, production provider certification or
Atomic cutover. S7 still owns Atomic's shadow migration and business invariants;
W19 authoring tooling remains after infrastructure, as agreed.
