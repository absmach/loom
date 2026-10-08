# Loom integration requirements for Synth

**Status:** Implementation brief; the running SynthAgent still uses Temporal.  
**Date:** 2026-09-15  
**Audience:** Loom and Synth maintainers  
**Scope:** Reuse Loom's Erlang/OTP orchestration and Mnesia persistence for bounded
Synth design workflows, embedded through Phoenix. Preserve Loom's standalone
coding product and the shared contracts proposed by the Lydian integration brief.

## Objective and decisions

A user starts a design or repair run against a specific board revision. Loom
coordinates model/tool operations, compiler validation, bounded repair and human
approval. Synth authorizes the operations, owns the design data, and decides
whether a candidate can become the accepted revision.

- Keep Loom in Erlang and expose a supported Erlang/Elixir-friendly embedded API.
- Keep Mnesia as the authoritative workflow store for Synth's Loom instance.
  A PostgreSQL backend requested by Lydian is a host-specific integration, not a
  prerequisite for Synth or a reason to remove Mnesia.
- Keep revisions, approval decisions, artifacts and product records in Synth's
  existing persistence layer. The SaaS currently uses Ecto/SQLite; this migration
  does not require changing that database.
- Use typed execution adapters for Rust/Synth operations. Rig is an optional model
  integration choice, not a requirement of Loom's orchestration contract.
- Keep Temporal available for existing runs until the replacement is qualified.
  A workflow has exactly one execution owner throughout its lifetime.
- Preserve the standalone coding profile. Do not add PCB concepts to Loom's core.

This brief supersedes the permanent-Temporal target in
[the earlier SynthAgent plan](../../synthagent.md). It specifies future behavior;
it does not assert that the current worker or Loom already implements these guarantees.

## Additions to the shared Lydian brief

The Lydian brief is a suitable shared foundation. Add these requirements to it:

1. **Pin execution semantics across deployments.** Persist workflow definition,
   adapter/protocol and policy versions. A deployment must resume a compatible
   version, explicitly migrate it, or suspend it with an actionable reason.
   Never silently interpret an old workflow using new defaults. Current
   authorization must still be checked even when the definition is pinned.
2. **Bind approval and evidence to immutable inputs.** An approval identifies a
   gate occurrence and exact candidate/input digest. A repair, revised objective,
   or changed acceptance policy invalidates approvals and evidence where relevant.
   Approval of one iteration must not authorize another.
3. **Specify the boundary between workflow storage and product effects.** A host
   effect may commit before Loom receives its result. Require durable effect
   receipts and reconciliation by operation ID, including when the stores differ.
   One authoritative workflow store does not eliminate this boundary.
4. **Define the deployment failure envelope.** Specify process restart, abrupt VM
   death, worker/node loss, partitions and storage loss separately. Define durable
   acknowledgement, ownership transfer, restart-safe deadlines, backup/restore
   and instance isolation. A Mnesia application stop/start test alone does not
   qualify all of these failures. The first Synth profile can be a single Loom
   node with retained durable storage; multi-node failover must be explicitly
   qualified before use.
5. **Bound graph and history growth.** Limit active work, repairs, dynamic graph
   changes, pending questions and payload sizes. Retain receipts or tombstones
   long enough that event pruning or restoration cannot resurrect old commands.

Keep the Lydian fixture as a shared-core milestone. Add the Synth fixture below
to exercise revision approval and effects spanning two stores. Neither product
should require the other's executor or business rules.

## 1. Embed Loom without coding prerequisites

Provide structured submission, status/event reads, question answers, gate
decisions and cancellation through an instance-scoped API. Accept a host-defined
workflow graph without invoking the Markdown/coding planner.

Synth supplies a workflow definition and version, scoped run identity, pinned
inputs, gate policy, limits and registered operations. Model-generated plans are
proposals; Synth validates them before they can change executable work.

A Synth project may have many runs. Keep Synth project ID, Synth run ID, Loom
workflow ID, task ID and attempt ID distinct. Submission retries with the same
scoped key and request digest return the original workflow; conflicting reuse fails.

Embedding must not start Git managers, merge coordinators, coding CLIs or a TUI.
Two embedded instances must not accidentally share registries, Mnesia keys,
capacity or context. Use the shared versioned map contracts rather than exposing
Loom's internal records to Phoenix.

## 2. Preserve product ownership and fresh authorization

| Owner | Authoritative responsibilities |
| --- | --- |
| Loom | Workflow/task/attempt lifecycle, scheduling, waits, retries, pending execution intents, execution events and recovery |
| Synth/Phoenix | Tenant and project permissions, user intent and constraints, revisions, approval decisions, acceptance, artifacts and capability claims |
| Execution adapter | Bounded operations, execution handles, progress/results, cancellation and cleanup evidence |
| Synth compiler | Diagnostics and validation evidence for the actual supplied design and configuration |

Trusted host context identifies the application, tenant, project, run and actor.
Neither model output nor a caller-supplied run ID establishes authority. Scope all
operations, event reads, subscriptions, artifact references and reconciliation.

Recheck permission before dispatch, approval, acceptance and resumption. Persist
safe actor identifiers and authorization references, not bearer tokens. Missing
authority or an authorization outage prevents new protected effects. Cleanup
must remain possible without granting permission to perform further design work.

Model text, findings and compiler output are data. They cannot change scope,
increase budgets, relax acceptance criteria or authorize a tool.

## 3. Pin design inputs and protect concurrent revisions

Every run captures its base revision ID and source content hash, objective and
constraints, workflow version, compiler/tool versions, component-registry
snapshot or digest, and validation policy. Each candidate identifies its parent,
source hash and the operation that produced it.

Persist candidates immutably with an inspectable diff. Creating a candidate must
not advance the project's current accepted revision. Retain bounded failed
candidate evidence needed to explain repairs and diagnose non-convergence.

Acceptance uses a conditional update against the expected current revision. If
another user or run advances the project, return a revision conflict. Rebase or
regeneration requires an explicit new candidate, validation and approval; never
silently overwrite the newer design.

Use the product's cryptographic content hashing convention for identity. Changing
source, registry, rules or compiler configuration must not reuse evidence with
an incompatible input digest. If a pinned dependency is unavailable after a
restart, suspend or explicitly regenerate evidence rather than substitute it silently.

## 4. Execute bounded, typed operations

Register operations such as inspection, candidate generation, validation,
candidate persistence and revision acceptance. Names and payloads should follow
the common Loom protocol; these are requirements, not claims of existing APIs.

The operation envelope carries schema version, trusted scope, workflow/task/attempt
identity, stable operation ID, input digest, generation/fence, deadline and resource
limits. A transport retry preserves identity. A deliberate new model attempt gets
a new attempt identity and an explicit accounting relationship to the logical step.

Support asynchronous submit, inspect/reconcile and cancel, with bounded results
or artifact references. Long compilation/routing jobs must not block the coordinator
from processing cancellation or approvals. Treat worker output as untrusted input
and validate it against the expected operation and schema before accepting it.

The adapter must declare effect semantics: read-only, billable generation,
duplicate-safe product mutation, or an uncertain external effect. Generic retries
must not assume that an LLM call is free or produces the same candidate twice.

Keep source-changing tools allowlisted. Prefer validated structured patches for
supported mutations; if complete source replacement is supported, make it an
explicit bounded operation with parent identity, diff and compiler validation.
Do not parse arbitrary chat or Markdown as mutation commands.

Reuse Synth's compiler/MCP boundary or Rust worker implementation. An existing
worker may be retained temporarily as an operation adapter, with its execution
ownership explicit. Avoid creating a second orchestration loop or queue that
independently assigns the same step.

## 5. Make validation and bounded repair compiler-grounded

Start with a bounded electrical repair workflow:

```text
Inspect pinned revision → Validate
    clean → Complete with evidence and no design mutation
    errors → Propose candidate → Validate candidate
                 ↑                    |
                 └── bounded repair ──┘
    passing candidate → Persist proposal → Await approval → Accept revision
```

Synth may require permission before draft generation according to its risk policy.
Permission to generate reversible drafts does not grant final revision acceptance.

Each required gate has an explicit result: passed, failed, not run, unsupported
or errored. Compiler unavailability, malformed output, timeout or an empty report
without successful execution cannot count as a passed gate.

Evidence binds the candidate/input digest, gate, tool/compiler version, rules and
registry configuration, execution identity, outcome and diagnostics/artifacts.
Electrical rule checks (ERC), physical design checks and design rule checks (DRC)
must have their own real evidence. Renaming a generic validation result is insufficient.

Synth decides whether a repair preserves the objective and improves the relevant
diagnostics. Reducing an error count by deleting required components is not
acceptable progress. Record the rationale and before/after evidence. Bound repair
iterations, total steps, elapsed time and model/tool spending. Resume, process
restart or transport retry must not reset those budgets. Repeated candidate hashes
and no-progress cycles must terminate with an explanation.

Loom records the gate decision and schedules its consequence. It cannot override
Synth's decision or translate model confidence into compiler evidence. A completed
repair run does not establish manufacturing readiness or board-family qualification;
those remain governed by [Synth's qualification system](../../qualification/README.md).

## 6. Bind approval to the exact proposed revision

A gate request must identify its occurrence, run, proposed revision and source
hash, expected accepted parent, evidence digest, objective/policy version and
authorized action. The user sees the actual diff, diagnostics and relevant risks.

Synth records the authorized approval or rejection durably and delivers a
duplicate-safe decision to Loom. The host decision is authoritative; Loom stores
the receipt/reference needed to advance its gate. Conflicting decisions or stale
gate IDs fail. A generic reusable `approve repair` signal is insufficient.

Before acceptance, Synth checks the decision, candidate association, required
evidence, current authority, execution generation and expected parent. Approval
for one candidate must not survive a relevant candidate, objective or policy change.

Waiting for approval consumes no execution-worker slot. Both the pending gate and
an accepted decision awaiting delivery must survive restart. Retry/resume commands
must not implicitly approve a gate. A rejected candidate cannot become accepted
through a later worker result.

## 7. Make product effects recoverable across stores

Use Loom's strengthened atomic storage contract for state, ordered events,
idempotency and pending dispatch/notification intents. Configure the durable
embedded profile to reject ETS or a backend lacking those guarantees.

Synth's product database and Loom's Mnesia state do not share a transaction.
Establish an explicit delivery protocol in both directions:

- Synth durably records a run-start or approval-delivery intent alongside its
  product record. Delivery uses a stable ID and can recover the original response.
- Loom dispatches only committed operation intents. Synth persists an operation
  receipt atomically with candidate persistence or revision acceptance.
- A repeated identical operation returns the original authorized receipt.
  Reusing its ID with different inputs fails. If the response is lost, Loom asks
  for that operation's outcome before deciding to execute again.
- Acceptance receipt lookup must work after the project's head has advanced
  further; an already committed acceptance is not a fresh parent-conflict failure.
  Receipt reads still require appropriate current authorization.
- Loom's execution state is authoritative for scheduling. Synth's run/step UI
  records are rebuildable projections with an event cursor and Loom instance/run
  identity; they cannot independently schedule or retry work.

Keep effect receipts and identifiers for the documented retry/recovery lifetime.
Content-hash deduplication alone does not replace operation identity: identical
content can occur in different runs or revision lineages.

## 8. Recover and cancel according to the operation's outcome

The execution adapter returns running, completed, safely retryable, cancelled or
uncertain outcomes, with bounded evidence. Recover saved results before starting
another model/compiler attempt. An unknown acceptance outcome must be reconciled
with Synth's receipt; it must not cause a second unconditional mutation.

Enforce single ownership of an active attempt and reject stale generations at the
product effect boundary. Process naming alone does not protect overlapping workers
during restart or deployment. Persist deadlines and retry schedules; document clock
assumptions and ensure restart never extends the configured work budget silently.

Distinguish cancellation requested, further effects fenced, execution stopped and
cleanup confirmed. Cancellation and revision acceptance must be ordered at the
Synth effect boundary: if cancellation wins, acceptance is rejected; if acceptance
already committed, report it truthfully. Cancellation cannot undo that revision.
Any rollback is a separately authorized revision operation.

Define the acknowledgement of a cancellation request accordingly. Loom may record
the request while host fencing is unavailable, but must not claim that all effects
are prevented or cleanup complete. A delayed remote worker must not gain authority
merely because its local process survived.

## 9. Expose bounded progress and account for expensive work

Publish scoped, cursor-based events for plans, attempts, validation, repairs,
questions, approval gates and terminal outcomes. Phoenix LiveView rebuilds from
durable snapshots/events after reconnecting. A best-effort notification may wake
the UI, but must not be the only record of a decision or result.

Keep full source, large reports and generated files in product-owned artifacts;
events carry bounded summaries and authorized references. Bind downloadable evidence
to the correct candidate. Redact secrets and separate raw tool output from UI text.
Define behavior for expired artifacts, deletion and event retention without making
an incomplete evidence set appear complete.

Use host admission/reservation and settlement hooks for model calls and expensive
compiler/routing work. Preserve reserved, settled and uncertain usage across
restart. Duplicate completion cannot charge twice, and unavailable usage is not
zero. Report provider/model identity and whether generation used a test fixture or
fallback. A fake provider must not silently satisfy production generation requirements.

## 10. Qualify the integration and migrate without double execution

The first Synth acceptance fixture is a pinned board with a known repairable
electrical error. A deterministic model adapter produces a candidate; the real
Synth compiler validates it; Phoenix persists it without changing the accepted
head. Restart Loom while waiting for approval, approve that exact candidate,
then simulate a lost acceptance response. Recovery must return the committed
receipt with one accepted revision and a complete evidence trail.

Use controllable fake adapters for failure injection, plus a real compiler fixture
for the acceptance path. Do not require a paid model for orchestration tests.
Keep model quality qualification separate from workflow correctness.

| Required test | Expected outcome |
| --- | --- |
| Duplicate start, conflicting reuse | One run for the identical request; conflict for different input |
| Two instances/tenants and forged scope | No cross-instance or cross-tenant reads, signals or dispatch |
| Crash before/after dispatch and abrupt VM restart | Committed work recovered; no invented completion or lost gate |
| Worker still running after coordinator loss | Reconcile its handle; no independent duplicate assignment |
| Duplicate, conflicting or stale result | Original receipt reused; conflict/stale generation rejected |
| Concurrent user edit or second run | Accepted head protected; stale proposal needs new validation/approval |
| Approval replay against another candidate | Rejected; only the bound candidate may advance |
| Permission revoked or authority unavailable | No new protected effect; workflow remains recoverable |
| Cancellation races with acceptance | One documented effect order; previously accepted effect reported honestly |
| Acceptance commits but response is lost | Recover original receipt, including after a later head change |
| Compiler absent, malformed report or missing required gate | Incomplete/failed result, never inferred success |
| Repeated repair/no progress and exhausted budgets | Bounded stop; limits and usage survive restart |
| Workflow/compiler/policy upgrade | Compatible resume, explicit migration or suspension; no silent reinterpretation |
| UI disconnect or projection delivery loss | Rebuild scoped view from durable events and receipts |
| Standalone coding regression | Existing coding profile, Git behavior and acceptance tests still pass |

Persist the chosen engine and workflow identity per Synth run. During migration,
new runs can select Loom explicitly; existing Temporal runs retain their owner.
Route queries, approvals and cancellation to that stored owner. Never shadow-run
mutating operations in both engines or start a fresh Loom run merely because an
existing Temporal run cannot be contacted.

Drain or explicitly cancel and reconcile old runs before removing Temporal.
Rollback of rollout configuration affects new admission only. In-flight Loom
runs still need their compatible owner available. Port/reuse the existing worker's
schema, registry and diagnostic behavior deliberately; do not conflate an engine
switch with an untested model-provider rewrite.

## Delivery order and ownership

1. **Loom:** Deliver the shared embedded API, optional coding profile, scoped
   authorization, atomic storage and asynchronous execution/recovery contracts
   together with the Lydian integration fixture.
2. **Synth:** Implement host operations, revision-bound approval, effect receipts,
   event projection and one electrical repair workflow against those contracts.
3. **Joint:** Pass the Synth fixture and crash/race matrix with Mnesia enabled.
   Document the single-node durability envelope and operational recovery steps.
4. **Synth:** Enable Loom for explicit new runs, retain routing for Temporal runs,
   then qualify design-from-intent and additional workflows separately. Physical
   design/DRC support requires its actual toolchain and evidence, not a workflow label.
5. **Joint:** Retire the Temporal path after successful qualification and drain;
   preserve standalone Loom regression coverage through every stage.

No step requires rewriting Loom in Elixir, replacing Mnesia with PostgreSQL,
moving Synth authorization into Loom, or enabling manufacturing orders.

## Current implementation references and gaps

- [Workflow](../../synth-agent-worker/src/workflow.ts): bounded repair and final
  approval already exist, but workflow kinds share a loop and approval uses the
  reusable `repair` label. This brief requires stronger identity and gate semantics.
- [Activities](../../synth-agent-worker/src/activities.ts): compiler/MCP calls,
  registry-grounded generation and revision callbacks are useful adapter inputs.
- [Gate evaluation](../../synth-agent-worker/src/gates.ts): diagnostic severity
  checking is not evidence that each distinct required gate actually ran.
- [Agent context](../../saas/lib/synth_saas/agent.ex): candidate persistence and
  conditional head advancement exist. Acceptance needs explicit approval/attempt
  enforcement and a duplicate-safe effect receipt for the new contract.
- [Run schema](../../saas/lib/synth_saas/agent/run.ex): already carries limits,
  policy/version fields and a workflow ID; engine ownership must become explicit.
- [Patch helpers](../../saas/lib/synth_saas/designs/patch.ex): structured operation
  types exist, but the text/regex implementation is not a complete compiler AST
  mutation layer. Preserve validation and do not overstate its guarantees.
- [Revision tests](../../saas/test/synth_saas/agent_test.exs): baseline behavior to
  extend with scoped approval, concurrent revisions and lost-response recovery.

These observations are from source inspection, not a completed security or
failure-recovery qualification. The requirements above define the acceptance work.
