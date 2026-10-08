# Embedded Loom implementation backlog

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

**Current execution roadmap (2026-10-04):** the
[complete implementation programme](loom-completion-plan.md) consolidates genuine
remaining work with the shared-service backlog. Its W12–W18 cover archive/receipt
lifecycle, external-effect-aware recovery, historical accounting, tracing, HA,
expanded qualification and other product integrations. The
[API ledger](service-api-coverage.md) tracks complete network/client coverage.
The dated checkpoints below remain history: PG-1–PG-8 subsequently closed for their
recorded scope, and UTC cron subsequently shipped. Follow current PostgreSQL
operations guidance; do not resume the removed Mnesia runtime or discarded-data import.

**Status:** Slices 01–05 foundations implemented; D3 portions of 06–10 qualified
for the [supported fixed-DAG recovery profile](../d3-qualification.md), 2026-09-18.
Advanced/deferred profiles and product integration slices 11–13 remain separate work.
D4 fleet and historical observability is complete for the
[measured supported profile](../d4-qualification.md). D5 bulk operations and
scheduling is complete for the [bounded single-owner profile](../d5-qualification.md).
D6 is complete for the [generic evidence profile](../d6-qualification.md);
the agreed three-item follow-up is also implemented and qualified.

**Product evolution (2026-09-21):** [ADR 0009](../../internal/decisions/0009-shared-loom-service.md)
accepts a shared Loom service alongside embedded deployment. Its network contracts,
distribution and two-application acceptance milestone belong to a separate planned
service track. This embedded backlog and current D6 checkpoint are unchanged;
the existing remote example is not a production server distribution.

**Architecture update (2026-09-17):** [ADR 0006](../../internal/decisions/0006-native-elixir-loom-code.md)
replaces the temporary coding compatibility runner with an Elixir application on
the public SDK. Native effects now have flushed dispatch intentions, result-aware
completion authorization and conservative uncertainty/cancellation handling. The
application uses a fixed graph. Explicit continuation of never-dispatched work is
available after verified completion; explicit retry additionally requires verified
retry-safe evidence and host authorization. D3's supported profile is now qualified;
the closure record explicitly defers broader lifecycle/distributed profiles.
Atomic commits, explicit outcome inspection and external cancellation
are implemented; local host Mnesia effect/receipt helpers are also qualified.
Durable budgets, authorized usage corrections and safe continuation are implemented. A quiescent full scoped
[backup/restore profile](backup-restore.md) and bounded generic
[standalone import](standalone-import.md) are qualified. Production remote effect
delivery, full archival/receipt expiry and historical accounting import are deferred
profiles rather than additional gates for the closed D3 milestone.
[Delayed retry](delayed-retry.md) now supports a durable, cancellable, explicitly authorized schedule. The historical slice descriptions below record earlier work.

**Date:** 2026-09-16
**Decision:** [ADR 0004](../../internal/decisions/0004-embedded-engine-and-public-interfaces.md)
**Architecture:** [Loom product architecture](loom-product.md)
**Requirements:** [Embedded integration contracts](embedded-loom.md)

This is the execution plan for the accepted architecture. The architecture document
owns product scope; this document owns implementation order and completion gates.
The [standalone plan](implementation-plan.md) retains existing delivery history.
Do not mark an item complete until its stated evidence is recorded.

## Dashboard delivery track

The [dashboard and engine roadmap](dashboard-roadmap.md) turns operator needs and
competitive observations into vertical deliveries. Its UI milestones do not waive
the durability, authorization or recovery completion gates in this backlog.

**Direction confirmed (2026-09-18):** keep building Loom's embedded engine. The
[Temporal and Argo design review](workflow-engine-lessons.md) selects improvements
to compatibility, testing, admission visibility and composition. Its future proposals
do not expand the current D3 gates or change the next implementation checkpoint.

## Outcome and boundaries

Build Loom as independent infrastructure for agentic AI development. Its public
contracts and execution semantics lead the implementation; the five owned products
are consumers and test environments. The quality target is a coherent, reliable
and operable alternative to established workflow engines, including Hatchet, Oban,
Temporal and Argo Workflows, demonstrated through tests and
reproducible comparisons rather than feature-count claims.

Each product imports `loom_elixir`, supervises an isolated Loom instance, supplies
its workflows/workers/policies and optionally mounts `loom_dashboard`. Public
boundaries are **Control API**, **Events and Query API**, and **Execution Protocol**.
The first useful demonstration is a non-coding workflow displayed live inside a
small Phoenix host. Customer execution follows durability and authority qualification.

Mnesia is the durable workflow store for all five products. ETS may remain for
ephemeral development/tests. There is no PostgreSQL backend, Ecto storage package
or cross-backend conformance project in this plan. Product databases remain owned
by their products, including any receipts that must commit with product effects.
The [storage decision](../decisions/0007-mnesia-storage-and-growth-boundaries.md)
records this choice's limits and reconsideration triggers; it is not a permanent
ban on a future architecture justified by measured requirements.

Implement Loom's agreed contracts first; products adapt their integration code
to those contracts. Lydian has no special authority over engine architecture or
storage. Use its brief to test a real workflow, not to preserve its preferred
internals. The same rule applies to Synth, Clara, Atomic and Parallax.

Keep Erlang for orchestration and use Elixir/Phoenix LiveView for SDK/dashboard
integration. Preserve coding behavior through the same public boundary. Existing
remote product APIs can be wrapped. Loom Server and its network interfaces are
planned under ADR 0009, outside this embedded backlog. FluxMQ, Propeller and a
plugin marketplace remain deferred.

Reuse current state machines and extract responsibilities incrementally. Do not
create a parallel generic engine that leaves the coding scheduler permanently
behind. Move coding behavior into Loom Code and preserve its regression tests. Its private
compatibility runner must be retired after the generic effects contract is qualified.

## Dependency order

| Slice | Deliverable | Depends on |
| --- | --- | --- |
| 01 | Versioned contracts and deterministic fixture specification | Accepted architecture |
| 02 | Instance-scoped services and storage access | 01 |
| 03 | Optional coding profile and structured workflow APIs | 02 |
| 04 | Importable engine and Elixir SDK | 03 |
| 05 | Dashboard host, Runs and Run detail | 04 |
| 06 | Atomic storage contract and Mnesia implementation | 03 |
| 07 | Fresh authorization, questions and bound approval gates | 06 |
| 08 | Durable asynchronous execution, reconciliation and cancellation | 07 |
| 09 | Persisted limits, accounting, version compatibility and retention | 08 |
| 10 | Dashboard actions and embedded release qualification | 05, 09 |
| 11 | Lydian authoring integration | 10 |
| 12 | Synth revision-repair integration | 10; use Lydian findings before release |
| 13 | Remaining product integrations and coding distribution | 11, 12 |

Each slice is a review boundary, not a promise that a large change fits in one
commit. Split mechanical migrations from behavior changes while keeping each
commit buildable. Dashboard work can proceed after 04 independently of storage
hardening; it must use the same public API, with test data clearly identified.
Lydian and Synth use the same qualified Mnesia workflow implementation.

## 01 — Define contracts against one fixture

**Delivered:** Native v1 validators, shared topology validation, bounded safe
payloads, canonical digest vector, result correlation and a reusable fixture
specification. See [v1 contracts](embedded-contracts-v1.md) for exact fields,
execution invariants and the remaining facade/adapter work. Validation is not
execution authorization; slice 03 supplies the fixture executor and policy.

**Work**

- Specify versioned maps and error categories for commands, reads/events, operation
  envelopes, results, questions and gate decisions. Keep internal records private.
- Pin the identity model: instance, trusted scope, host resource/run, workflow,
  task, attempt, operation, command idempotency key and expected revision.
- Specify canonical request digests, event cursors, capability declarations and
  backend guarantees before consumers depend on them. Module names may remain
  provisional; required semantics may not.
- Specify legal state transitions and invariants, including model-proposed versus
  authorized work, uncertain effects, terminal outcomes and stale generations.
  Define bounded branching/fan-out and graph changes independently of any product.
- Define a fixture: confirmed input → deterministic draft → review → host gate →
  accepted result. Include delayed completion, rejection, failure, cancellation
  and uncertain execution modes. No model, Git repository or paid service.
- Map current module ownership into engine versus coding; record package dependency
  edges and the storage migration strategy before moving source files.

**Code anchors:** `loom_api`, `loom_store_backend`, `loom_worker_adapter`,
`loom_project_sup`, `loom_scheduler` and existing record definitions.

**Done when:** envelope validation and graph fixtures have concrete examples of
accepted/rejected input, no host API exposes records, and the fixture can be used
unchanged by the Erlang tests and later SDK/dashboard consumer. This slice does
not require implementing all future methods or a plugin loader.

## 02 — Introduce explicit instances

**Delivered:** Host-owned instance supervision; fixed startup options; scoped
context, notifications, capacity and dynamic project supervision; explicit store
handles throughout task/coordinator paths; supervisor-owned ephemeral ETS; and
Mnesia recovery per instance. Library application startup no longer initializes
standalone storage. The standalone composition root retains its named services
and compatibility entry points during facade extraction.

Tests execute colliding project/task IDs in two instances, reject cross-instance
capabilities, isolate cancellation/results/notifications/costs, restart one service
tree while the other runs, restore Mnesia state, and preserve host-owned tables.
The existing coding lifecycle is reused. The record-based project start helper is
internal migration scaffolding, not the SDK or a public structured workflow API.

**Work**

- Add an explicit instance supervisor/reference and validated immutable startup
  configuration. Start context, capacity, notification and workflow services per
  instance; stop resolving them by mandatory global names.
- Thread instance dependencies through coordinators and task processes. Replace
  application-global backend selection with store handles, instance-scoped keys
  and scoped lists/events. Keep test ETS ownership local to each instance.
- Move default standalone initialization to the standalone composition root.
  Library application loading must not create a default workflow instance or
  initialize/destructively reset another host's store.
- Keep legacy standalone entry points delegating to an explicitly selected default
  coding instance. Mnesia schema lifecycle must coexist with a host using Mnesia.

**Code anchors:** `loom_sup`, `loom_project_sup_sup`, `loom_context`,
`loom_capacity_manager`, `loom_notification_service`, `loom_store`, store backends
and application startup modules.

**Done when:** two instances can use identical logical IDs without collisions,
share no context/capacity, list only their own records, and stop/restart independently.
The existing standalone startup remains functional. This is logical isolation;
it does not assert that arbitrary in-VM code is sandboxed.

## 03 — Run structured workflows without coding prerequisites

**Delivered:** Native `loom_control` and `loom_query` facades; default embedded
profile with explicit read-only operation registration and deny-by-default host
policy; draft → review → bound host approval; scoped reads/events/listing and
cancellation. The same project coordinator, task state machine, scheduler,
capacity manager and supervised worker lifecycle run both profiles. Generic worker
supervision now belongs to core. Coding services start only in the coding profile;
legacy standalone APIs retain their existing entry points.

The fixture exercises two isolated instances and multiple workflows sharing logical
step IDs, concurrent duplicate admission, rejected/stale decisions, revocation,
bounded results/aggregate inputs, capacity denial, deadlines and Mnesia restart.
Interrupted or unresolved operations suspend without replay. Only local read-only
operations are admitted in this slice: durable effects, receipt atomicity, retries,
questions and customer qualification remain in 06–10. Independent consumer build
closure is 04. See [implemented native APIs](embedded-contracts-v1.md#implemented-native-apis)
and [validation evidence](../validation.md#structured-workflow-facades--september-16-2026).

**Work**

- Make repository, merge, Markdown planner and local CLI workers optional children
  of a selected coding profile. Decouple workflow completion from repository merge.
- Implement graph submission and scoped status/event reads through public APIs.
  Validate dependencies, bounded graph growth and registered typed operations.
- Add an execution abstraction usable by the deterministic delayed worker. Keep
  lifecycle coordination responsive and distinguish questions/gates from worker
  execution. Implement the fixture's host decision and cancellation paths.
- Route coding behavior through the same generic lifecycle, with Git recovery and
  code validation rules supplied by its profile.

**Code anchors:** `loom_project_sup`, `loom_api`, `loom_project_coordinator`,
`loom_scheduler`, `loom_task`, review/acceptance coordinators and coding adapters.

**Done when:** the full fixture completes or cancels in two isolated instances;
no Git manager, shell helper, model CLI or TUI starts for an embedded profile.
Standalone graph, approval, Git and merge regressions pass. All fixtures use an
explicit test authorization policy; durable customer execution is still unavailable.

## 04 — Package the engine and ship the Elixir SDK

**Delivered:** Separate Mix entry points for store/core; `packages/loom_elixir`
with native facade calls, named supervision, graph/command builders, operation and
policy behaviours, bounded authorized event subscriptions and fixture/test helpers.
The SDK imports only core/store and OTP dependencies. Mnesia is packaged through
store metadata without starting a schema on library load. Generic log notifications
now belong to core; coding runtime hooks remain in the standalone Rebar build.

`examples/embedded_host` runs two scoped instances, completes/cancels the unchanged
fixture and consumes events. `scripts/check_embedded_package.py` verifies fresh path
and exact-commit Git consumers, builds the fetched consumer after removing its
original checkout, and boots its release twice against Mnesia. No coding runtime,
adapters, CLI or TUI application is included. The test uses a temporary local Git
snapshot; no Hex package or public SDK version has been published. See the
[SDK guide](../../../packages/loom_elixir/README.md) and
[validation evidence](../validation.md#elixir-sdk-and-independent-consumers--september-16-2026).

Subscriptions poll the existing native event API and require acknowledgment of
one page before reading another. They own no scheduling or durable workflow state.
Atomic commits, remote effects, minimum-version CI and customer qualification
remain later work. The subsequent Loom Code extraction removed the remaining
coding helper modules from core and preserved them inside the product package.

**Work**

- Establish independently buildable engine application/package boundaries in the
  Rebar3 tree. Remove coding runtime dependencies and its native compile hook from
  the engine consumer build; keep them in standalone coding builds.
- Create `packages/loom_elixir` as a Mix package with supervision helpers, client
  functions, workflow builders, adapter behaviours, subscriptions and test helpers.
- Complete an actual dependency closure: every required OTP application must be
  resolved by a clean consumer. A path to today's root umbrella is insufficient.
- Qualify local path dependencies and a pinned clean Git/package consumption path.
  Document the exact install/start/submit/query procedure only after it runs.

**Done when:** a fresh Elixir consumer starts two instances, runs the fixture,
receives scoped events and builds a release without the coding runtime. The SDK
calls the engine in-process and owns no second scheduler or workflow database.

## 05 — Deliver the first visible dashboard

**Implemented:** optional `packages/loom_dashboard` and `examples/dashboard_host`.
Read-only Runs/Run detail use the SDK, a host session resolver, scoped compiled
styles, SVG graph hooks and bounded native timing/attempt/result projections.
Browser checks cover filters, selection, pan/zoom, disconnect/catch-up and mobile
layout. A clean Git consumer release serves packaged assets after removal of asset
sources. See the [integration guide](../../../packages/loom_dashboard/README.md).

**Work**

- Create `packages/loom_dashboard` and `examples/dashboard_host` as Mix projects.
- Build Runs and Run detail using LiveView/HEEx, scoped compiled Tailwind styles,
  shared design tokens, SVG and small graph interaction hooks.
- Display step state, waiting reason, attempts, duration and bounded logs/results.
  Keep filters/bookmarks in URL parameters and large histories paginated.
- Use a host integration module for instance and actor/resource scope. Read only
  through the Events and Query API. Notifications trigger durable catch-up;
  reconnect must not rely on notifications missed while disconnected.

**Done when:** users can watch the fixture change state and inspect the blocked
step; filters, graph interaction and reconnection work. A host release serves the
packaged assets without host Tailwind reconstruction. No workflow dies when its
LiveView exits. This is the first demo checkpoint, not a production-readiness claim.

## 06 — Make transitions and dispatch intentions atomic

**Progress (2026-09-17):** conditional commits and backend capabilities are implemented.
Generic admission, task/attempt transitions, gate/cancel receipts and restart suspension
use transactions; scoped version-zero migration backs up and preserves IDs/counters.
Competing commits, rollback, racing gate decisions and abrupt VM exit are tested.
Quiescent full scoped backup/restore, restored schema upgrades and host receipt/fence
preservation are now qualified; see [backup and restore](backup-restore.md).
Bounded offline [standalone-to-scoped import](standalone-import.md) now preserves
generic identities, records, counters and receipts with backup/recovery qualification.
Historical product-specific coding records are rejected intact; their conversion
belongs to a compatible product deployment rather than the generic engine.

**Work**

- Introduce backend capability reporting, schema versions and a conditional commit
  operation covering state, ordered events, effect intents and command outcomes.
- Replace split record/event writes on generic lifecycle paths with that operation.
  Commit graph admission and its idempotency outcome consistently too.
- Implement transactional Mnesia semantics with a documented durable acknowledgement
  boundary. ETS may implement in-process behavior but must advertise no durability.
- Define and test migration of existing standalone records, including scope keys
  and counters. Back up fixture databases and reject unsupported schema versions;
  never reset existing persisted projects to make new startup work.

**Code anchors:** `loom_store_backend`, `loom_store_mnesia`, `loom_store_ets`,
record definitions and write sites in task/scheduler/coordinator/context modules.

**Done when:** competing expected revisions yield one committed outcome; identical
command replay returns its original result; conflicting reuse fails; injected
transaction failures leave neither orphan events nor dispatchable partial intents.
Abrupt VM restart preserves acknowledged state within the documented profile.

## 07 — Enforce host authority and exact gate decisions

**Work**

- Enforce trusted scope and current host authorization on all commands, queries,
  event subscriptions, effect dispatch and resumed protected work. Carry actor
  identifiers/authority references rather than stored bearer credentials.
- Bind gate occurrences to candidate/input, objective/policy and evidence digests.
  Persist host decision receipts; reject stale, conflicting or misbound decisions.
- Make question answers idempotent and scoped. Keep explicit trusted-local policy
  for coding and a bounded cleanup authority path when permission is revoked.

**Done when:** forged scope, revoked/unavailable permission and cross-candidate
approval replay are rejected; waiting uses no execution slot; permission to view
a run does not grant retry/approval/cancellation. SDK/UI checks cannot bypass API
enforcement, and invalid approval cannot become acceptance via a delayed result.

## 08 — Qualify asynchronous effects and cancellation

**Progress (2026-09-17):** explicit, authorized outcome inspection is implemented
through optional host `inspect/2`, native/SDK commands and dashboard confirmation.
Checks are bounded, supervised, idempotent and interrupted on restart; correlated
host evidence can settle an attempt without resuming its run. See the
[recovery contract](effect-reconciliation.md). Explicit `cancel_effect` now calls the
optional host `cancel/3` once, records cancellation intent separately and verifies
its outcome. Host fixtures race cancellation fences with late completion. Opt-in
[remote submission](remote-submission.md) now provides bounded `submit/2`, private
persisted work references, separate authority and recovery without resubmission.
Explicit continuation after verified completion is implemented. Production external
fence/inbox/outbox delivery remains open. Explicit retry now consumes a verified
retry-safe certificate, with separate authority and preserved attempt evidence.
The [host Mnesia helper](host-effect-boundary.md) now commits local host mutations,
receipts and fences durably with bounded admission and crash/race qualification.
The [remote receiver boundary](remote-effect-boundary.md) now qualifies pre-acceptance
fences, lost request/acknowledgement, duplicate delivery, a surviving receiver worker
after sender VM death and durable receipts across receiver restart. This covers the
receiver's transactional Mnesia mutations. The [durable sender outbox](durable-outbox.md)
now preserves original delivery/fence intent, bounded claims/backoff, current host
authority and verified receipts across sender restart. The
[remote host example](../../../examples/remote_host/README.md) now integrates pinned,
authenticated loopback delivery with public SDK submit/inspect/cancel adapters;
five sender and two receiver boots qualify lost replies, cancellation, reconciliation,
capacity/usage settlement and explicit continuation. General network deployment and
external effects beyond this receiver profile remain unqualified.

**Work**

- Dispatch only committed intents. Persist stable handles, operation/attempt IDs,
  fences, deadlines and bounded results through submit/inspect/cancel adapters.
- Reconcile still-running, completed, cancelled, safely retryable and uncertain
  operations before deciding on a new attempt. The synchronous coding adapter can
  bridge to this lifecycle with coding-specific recovery evidence.
- Specify host inbox/receipt/outbox helpers and conformance tests. A product mutation
  and its receipt commit together in the host store; Loom cannot invent that atomicity.
- Persist requested cancellation, effect fencing, stopped execution and cleanup
  separately. Define cancellation/acceptance ordering at the host effect boundary.

**Done when:** crashes around dispatch, a surviving worker, lost results, duplicate
completion, stale generations and cancellation races converge to truthful states.
Unknown external effects do not trigger automatic duplicate execution. Neither a
terminated BEAM process nor a sent cancel message counts as remote cleanup evidence.

## 09 — Preserve limits and execution semantics across recovery

**Progress (2026-09-18):** opt-in [outstanding-operation capacity](operation-capacity.md)
uses durable attempts as reservations, counts queued/uncertain work across restart,
and releases only settled or undispatched work. Admission and denial are atomic;
SDK/dashboard expose held/released/denied evidence. [Budget reservations and verified usage](operation-budgets.md) now enforce instance/workflow
microunit ceilings and preserve unknown usage through restart. Explicit continuation
preserves completed work, cumulative admission limits and original deadlines. The
quiescent full backup/restore profile retains these values and host effect evidence.
Explicit retry now acquires new reservations while retaining prior charges and
unknown usage. [Delayed retry](delayed-retry.md) now persists one explicitly authorized
schedule with due-time checks and cancellation. [Fixed-DAG repair guards](repair-progress.md)
now count admissions and stop repeated candidates/unchanged host progress; satisfied
steps preserve verified output without an executor call. Authorized accounting
corrections retain original settlements and bounded adjustment history across replay
and abrupt restart. Opt-in [event retention](event-history.md) now pins a per-workflow
window and atomically preserves command audit when pruning, with explicit cursor
expiry and SDK/dashboard recovery. Legacy accounting import, broader archive/receipt
lifecycle and dynamic repair planning remain open.

**Work**

- Reserve capacity/budget by operation, settle once, release when appropriate and
  preserve uncertain usage. Define reconciliation of reservations around dispatch.
- Persist cumulative repairs/steps, elapsed deadlines and retry schedules. Detect
  repeated candidates and no-progress loops through host-supplied evidence.
- Pin workflow, adapter/protocol and policy versions; resume compatible versions,
  explicitly migrate, or suspend. Check current authority despite version pinning.
- Bound history, payloads and pending waits; implement cursor expiry and receipt
  retention rules. Document clock assumptions, backup/restore and storage-loss handling.

**Done when:** concurrent admissions cannot spend the same reservation; replay cannot
charge twice; restart cannot replenish limits; missing usage remains unknown;
upgrades do not silently reinterpret runs. Retention/restore tests do not resurrect
old commands or make incomplete evidence appear complete.

## 10 — Complete operator actions and release qualification

**Work**

- Add Needs attention, questions and candidate-specific approval panels to the
  dashboard. Actions use the Control API, stable command IDs and host authority.
- Display uncertain execution and requested cancellation honestly. Add worker/usage
  API projections now; expand their UI after the first product fixtures if necessary.
- Run the shared crash/race matrix, permission tests, release/asset checks and
  standalone regressions. Record exact supported failure envelopes and limitations.

**Done when:** a disconnected UI recovers pending gates, duplicate clicks have one
decision, revocation affects an already-connected view, and worker output cannot
become authority. No paid models are needed for engine/UI qualification. Review
against the original briefs before declaring an embedded release ready.

## 11–13 — Integrate and migrate products

**11, Lydian:** adapt its broker, authorization and accepted requirements to one
test-authoring workflow. Store workflow state in Mnesia and use the shared SDK.
Store product-effect receipts atomically with effects in Lydian's own database;
reconcile them by operation ID across the two stores. Pass restart,
cancellation, revoked permission and lost-effect-response cases before customer
admission. Keep browser isolation, business acceptance and evidence ownership local.

**12, Synth:** implement one electrical-repair workflow using a deterministic model
adapter and the real compiler. Persist a candidate without advancing the head,
restart at approval, approve the exact candidate, lose the acceptance response and
recover its receipt even after a later head update. Preserve expected-parent checks.
Record engine ownership per run; drain Temporal runs without assigning their work
to Loom again. Do not combine this with a model-provider rewrite.

**13, repeatability:** integrate Clara's draft/review, Atomic's sandbox generation
and Parallax's inference/plan workflows in separate product changes. Use the same
SDK, dashboard and conformance suite. Replace generic orchestration loops with
explicit ownership migration; retain worker placement and domain rules. Finish
coding extraction against a pinned public engine API before moving repositories.

**Done when:** each selected workflow has product-specific acceptance evidence,
one scheduling owner, scoped operations and no copied orchestration implementation.
Dashboard Worker/Usage screens use the same projections across products. Further
workflow types are separate product qualification work.

## Checks and evidence

Apply the architecture's [engineering principles](loom-product.md#engineering-principles)
throughout this backlog. A passing happy path is insufficient evidence for an
execution guarantee.

- Run focused EUnit tests for changed modules, then the full deterministic suite
  when integration behavior changes. Preserve standalone wiring and coding tests.
- Build with `rebar3 compile`, package using `rebar3 escriptize` and `rebar3 release`
  after dependency/supervision changes. For `rebar3 xref`, distinguish undefined
  calls from the repository's documented unused-export warnings.
- Add Mix formatting, compilation, ExUnit/LiveView tests and release checks as the
  packages appear. Verify graph interaction/reconnection in a small browser test.
- Use controllable fake executors and explicit crash barriers. Test real abrupt
  VM death as well as application stop/start. Real compiler evidence belongs to
  Synth's fixture; paid provider quality tests remain separate.
- Add CI commands as each package is introduced. This checkout currently has no
  `.github` workflow directory; do not assume these checks are already automated.
- Record completed slice, tests, revision and limitations in
  [validation history](../validation.md); update the pending status here.
- Add state-machine invariant/property tests around transition and event rules,
  alongside the explicit race/crash scenarios. Check that SDK and UI entry points
  cannot bypass the same invariants.
- Establish repeatable latency, recovery, memory and bounded-history benchmarks
  after the first embedded fixture runs. Set budgets from measured baselines and
  investigate regressions before release; make no unmeasured scale claims.
- Before an external product release, compare a representative agent workflow
  against relevant Hatchet, Oban, Temporal and Argo Workflows configurations using
  equivalent semantics; use the [comparison scenarios](workflow-engine-lessons.md#evidence-for-excellence).
  Capture integration effort and operational steps as well as performance.

## Storage and operational follow-up

The accepted [PostgreSQL transition](postgresql-transition.md) supersedes storage
selection work in the historical ADR 0007 follow-ups below. Their retention,
external-effect and workload constraints still apply; changing the database does
not by itself qualify a shared service or automatic failover.

Track the [ADR 0007 follow-ups](../decisions/0007-mnesia-storage-and-growth-boundaries.md#follow-up-work-and-reconsideration-triggers)
as separate work: full-run/payload archival and terminal-process lifecycle,
larger-history/long-duration measurements, and qualified ownership/failover.
Preserve receipt replay, accounting and restore evidence when designing retention.
SQL-backed hosts need an explicit cross-store delivery/receipt protocol; the
existing Mnesia outbox does not provide a PostgreSQL transaction bridge.
These items do not reopen D3/D4 or replace the D5 checkpoint below.

## Optional tracing follow-up

[ADR 0008](../../internal/decisions/0008-optional-opentelemetry-tracing.md) defines a separate
OpenTelemetry tracing slice before broader remote-executor deployment
qualification. Preserve existing API metrics and Prometheus export; add API,
dispatch and attempt spans, process/transport context propagation, and explicit
retry/restart correlation. Hosts own sampling and export. Qualify sensitive-data
exclusion, bounded queues, exporter failure and enabled/disabled overhead against
deterministic fixtures. Durable receipts/accounting remain authoritative.
This is accepted direction, not implemented tracing, and does not replace D5 below.

## Next implementation checkpoint

**PG-1 through PG-4 are complete:** PostgreSQL
[effect receipts](../pg4-effects.md) and [outbox claims](../pg4-outbox.md) are
implemented, including [receiver identity](../pg4-receiver-identity.md) and the
[remote host integration](../pg4-remote-host.md). The
[dashboard PostgreSQL profile](../pg4-dashboard-host.md) and
[embedded host/package consumers](../pg4-embedded-host.md) are qualified. Follow the
[PostgreSQL transition plan](postgresql-transition.md) and
[ADR 0011](../../internal/decisions/0011-postgresql-single-durable-store.md).
[PG-3 qualification](../pg3-qualification.md) closes engine/SDK parity, the complete
transaction/error audit, bounded physical storage for accumulated evidence, and
restart/failure checks. All 29 release stages passed on the same source digest as
the PostgreSQL gate.

**PG-5 offline migration and rehearsal is complete for the revised scope.** The
[pinned legacy exporter and bundle verifier](../pg5-offline-export.md) and
[resumable inactive-target archive staging](../pg5-archive-staging.md) are
implemented. [Native SQL projection](../pg5-native-projection.md) is also
qualified for inactive copying. [Read-only engine preflight](../pg5-engine-preflight.md)
is qualified for its inactive diagnostic boundary. The
[completion implementation](../pg5-migration-rehearsal.md) adds reviewed dashboard
host migration, authority/signature checks, public-view comparison, atomic
activation and abort. Full fixture qualification has passed. On 2026-09-24 the user
confirmed that Mnesia holds disposable test data and waived its transfer; the
preview-clone import gate is no longer required. The rollout will use fresh PostgreSQL.
Full SQL host/restore/performance qualification, fresh-database rollout and Mnesia
removal remain PG-6 through PG-8. D6 stays closed; Airlock and the
shared service remain separate product work.

**PG-6.1 is implemented; final consolidated acceptance is pending:** the [consolidated SQL release runner](../pg6-release-qualification.md)
now covers the coding suite and its packaged SQL recovery, fresh dashboard package
consumer, and existing engine/SDK/host/browser gates on one unchanged candidate.
Backup/PITR, persistent-media failures, fixed workload tiers and final operating
runbooks remain PG-6.2 through PG-6.5. The user requested moving on after the
dashboard fixes passed; the remaining same-candidate rerun is deferred to PG-6.5.

**D6 is complete for the [generic evidence profile](../d6-qualification.md).**
The original shared coding/non-coding contract gate is satisfied. No additional
D6 feature work is required; the agreed three-item follow-up is also implemented and qualified.
The separately authorized three-item follow-up now implements durable host identities,
late/corrected numeric reports and explicit artifact lifecycle boundaries. See
[attempt reports](attempt-reports.md) and [artifact lifecycle](artifact-availability.md).
Airlock, shared-service deployment and additional archive services remain separate
future tracks; no provider integration is required to close this delivery.

The planned [Airlock integration](../../internal/decisions/0010-airlock-agent-execution.md) and
shared-service evolution remain future tracks. Do not start them or invent another
D6 slice as part of milestone closure.

**D5 is closed** under its [scope and evidence record](../d5-qualification.md). The
implemented baseline includes the
[bulk cancellation contract](bulk-cancellation.md): native/SDK commands and opt-in
dashboard selection, exact preview/reason, asynchronous dispatch, per-item outcomes
and passive reconnect are implemented. Filtering preserves the reviewed target set;
continuing pending items is explicit. [Native/SDK bulk retry semantics](bulk-retry.md)
are implemented using existing verified retry eligibility, attempt fences and
per-item receipts. Opt-in dashboard retry selection, exact step/attempt preview,
reason confirmation and operation-aware saved receipts are implemented, including
explicit pending continuation. [Runtime local worker capacity](runtime-capacity.md)
now supports authorized native/SDK changes, durable pause/drain/resume and immutable
receipts. The opt-in dashboard editor adds exact revision/instance confirmation,
required reasons, current authority and passive saved receipts.
[Outstanding-operation controls](runtime-outstanding-capacity.md) now add native/SDK
commands, atomic admission ordering, durable settings and passive receipts. The
reservation panel reads the effective ceiling. Its opt-in dashboard editor now adds
finite/closed/unlimited previews, fresh authority and passive historical receipts.
[Runtime budget administration](runtime-budget.md) now adds native/SDK commands,
separate observation/management authority, durable settings/receipts and unchanged
accounting history. Its independent dashboard editor adds finite/zero/disabled
previews, hidden disabled amounts, current authority and passive historical receipts.
[Recurring schedules](recurring-schedules.md) now implement the native/SDK fixed UTC
interval profile with local ownership, explicit skip/coalesce policy, pause/resume,
manual triggers and durable occurrence identities/history. Opt-in dashboard controls
now add approved-template paused creation, exact confirmations, passive receipts and
paged occurrence/run inspection. All 27 combined release stages passed on the
committed candidate. Calendar/cron and local-timezone rules remain separate from
this interval profile.

[D4 qualification](../d4-qualification.md) records completed cohort/index,
execution/capacity, reservation, finish-history, executor, usage, telemetry and
navigation slices, plus the concurrent viewer/executor matrix. The measured
100/1,000-run, 0/1/8-viewer envelope and 26-stage release checks passed on the same
candidate. These measurements do not establish arbitrary fleet-scale capacity.

[D3 qualification](../d3-qualification.md) records the completed compatibility audit,
combined 26-stage release matrix, 265 suite tests and supported failure boundaries.
Event retention preserves command audit/receipts; accounting corrections preserve
original evidence and unknown reservations; the quiescent full restore and bounded
generic import profiles remain qualified under their documented preconditions.
Production transport/distributed ownership, live rollback, full archival/receipt
expiry, historical accounting backfill and dynamic graph changes are explicitly
deferred profiles. They require separate contracts and must not weaken the closed
D3 guarantees when introduced.
