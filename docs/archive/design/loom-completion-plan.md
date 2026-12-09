# Loom complete implementation programme

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

## v0.1.0 platform release scope — 2026-10-08

The owner requested closing the Loom platform release with a tag and building the
Jarvis coordinator later in a separate repository. This supersedes the earlier
four-batch release gate below: Atomic migration and live provider acceptance are
deferred integration work, not prerequisites for this platform tag. Jarvis is an
application using Loom and Airlock; it is not a new engine feature or part of this
repository's release.

Release `v0.1.0` contains the implemented platform and its deterministic
qualification. Independent Codex CLI/Claude Code authoring trials remain unrun;
the release does not claim measured model-authoring reliability. Physical-host
HA, PostgreSQL promotion, longer soaks and target-provider guarantees retain their
documented qualification boundaries. Deferral does not turn these gates into
passing evidence or mark the wider implementation programme complete.

Closure consists of checking fresh package consumers and the functional release,
reconciling shipped documentation, recording installation/upgrade instructions and
known limits, and committing and pushing an annotated `v0.1.0` tag. See the
[release notes](../../releases/v0.1.0.md) for the shipped scope and evidence.

## Earlier agreed scope — four batches — 2026-10-08

The owner agreed these four batches as the remaining scope for the next Loom
release before the platform-tag decision above. This historical checklist superseded older
sequencing and statements below that require every platform workstream or named
product integration before a release. The wider programme remains historical
context and a later backlog; it must not silently expand this release.

Existing completed engine, service, worker, dashboard, lifecycle, Compose and AF1
work is the starting point. Delivery status and remaining evidence gates are recorded below.

| Batch | Remaining work | Completion evidence |
| --- | --- | --- |
| 1 — Finish agent authoring | Full CLI/MCP coverage; reviewed deployment/promotion and immutable versions; authoring for loops, waits/signals and children; budget/effect summaries and recovery diagnostics | Two independent agent clients complete the documented development/deployment cycle; reproducible model-based evaluations publish thresholds, budgets, all attempts and results; deterministic execution and authorization checks pass |
| 2 — Finish timezone scheduling | Local-timezone and daylight-saving behavior alongside existing UTC scheduling | Skipped/repeated times, restart, catch-up and overlap behavior pass deterministic tests |
| 3 — Deliver HA and qualify scale | Coordinator failover and fencing on a specified supported topology; larger-history, sustained-load and soak qualification | Owner crashes, partitions and recovery preserve execution/accounting guarantees; published workload, capacity and recovery limits are supported by retained evidence |
| 4 — Qualify providers and migrate Atomic | Actual provider execution, cleanup, cancellation and usage accounting; reviewed real-history replay; selected bounded production cohort; observation, settlement, legacy drain and removal | Target-environment evidence confirms effects and accounting; rollout and recovery gates pass; replaced Atomic execution paths are retired |

Release closure is included in these batches: fix blockers exposed by acceptance,
reconcile public documentation with shipped behavior, finish installation and
upgrade/recovery instructions, verify release packaging and compatibility, record
known limits and release notes, and tag the tested candidate. This is not a fifth
feature batch. Release readiness requires passing evidence for the final candidate,
not implementation checkmarks alone.

External dependencies remain explicit: model access and an agreed evaluation
spending budget; the HA target environment; provider infrastructure and credentials;
reviewed Atomic histories and cohort selection. This scope agreement does not
authorize edits, deployments or production actions in other repositories. Atomic
and Airlock changes still require repository-specific authorization under the
repository boundary below. Record blocked gates honestly; fixtures cannot replace
live qualification.

Further Lydian, Synth, Clara and Parallax integrations (W18/S8) are outside this
release. New capabilities require an explicit scope decision from the owner;
necessary fixes and evidence for the four agreed batches remain in scope. Once
these batches and release closure pass, the release can ship without another
platform feature milestone.

## Batch 1 delivery status — 2026-10-08

The first agreed batch now implements advanced JSON authoring, generated CLI/MCP
coverage, reviewed immutable artifact staging/activation and evidence-linked
inspection. Deterministic SDK/HTTP/worker and isolated PostgreSQL/Compose acceptance
has passed; final evidence and limits are tracked in
[the batch 1 record](authoring-batch1.md). The independent-client evaluation runner
is prepared, but model trials, their fixture/judge configuration and account/spend
authorization remain open. Batch 1 is not fully qualified. The owner explicitly
requested proceeding to batch 2 after committing this delivery.

## Batch 2 delivery — timezone scheduling

The owner explicitly authorized this batch after batch 1 was committed and pushed.
Named IANA cron timezones, fixed DST gap/fold policy, persisted rule snapshots,
SDK/API/CLI/MCP/dashboard support and PostgreSQL schema 15 are implemented.
[The batch 2 record](timezone-batch2.md) tracks the focused acceptance evidence and
upgrade contract. Batch 1's model evaluation gate remains separately recorded;
this batch does not expand the agreed release scope.

## Batch 3 delivery — coordinator HA and scale

The owner authorized this batch after timezone scheduling. The opt-in
`Loom.Server.HA` wrapper runs two candidates against one authoritative PostgreSQL
primary, preserving native ownership/transaction fences and conservative remote
recovery. The fail-stop host and local dashboard Compose deployment remain available.
[ADR 0013](../../internal/decisions/0013-coordinator-failover.md) specifies the topology,
partitions, deployment/upgrade rules and thresholds declared before measurement.
[The batch record](ha-scale-batch3.md) records nine passing fault/recovery scenarios
and 2,273 workflows over ten minutes at 164 ms request p95. The bounded two-process
profile is qualified. Multi-host infrastructure and database promotion remain deployment
qualification boundaries; this profile does not manage PostgreSQL HA.

## Batch 4 — provider acceptance and Atomic migration

The owner requested starting batch 4 after the batch 3 checkpoint. The
[batch 4 record](providers-atomic-batch4.md) tracks current-candidate compatibility
checks, live inputs and the remaining rollout/retirement sequence. Existing
acceptance controls and synthetic fixtures are preparation; real-history parity,
target-provider cleanup/accounting and observed production drain still require
their own evidence. Batch 1's independent-client model trials remain open.
The refreshed local baseline passes 178 focused contracts, all 1,769 precommit
tests, the recovery/acceptance drills and nine synthetic parity cases. This does
not activate a cohort or close batch 4; its live inputs are still pending.

## AF1 delivery — 2026-10-08

The next Loom-only slice from the restart handoff is implemented: native-derived
fixed-workflow schemas, bounded source diagnostics, scoped operation/workflow
catalogue, development commands, coding/document scaffolds, deterministic SDK
fixtures, immutable local registration and Compose worker execution. Submissions
can bind an expected definition digest. Existing execution and recovery ownership
remain in the engine and independent worker runtime.

Start with [Authoring](../../authoring.md). The [contract and baseline](authoring-v1.md)
and [qualification record](../../internal/qualification/af1/README.md) distinguish deterministic
acceptance from the unmeasured model-based authoring baseline. AF1 tooling delivery
does not close AF-09, full W19, A4–A6, HA or external integrations. The historical
restart section below records the starting state; its “implementation has not
started” statement is superseded by this delivery.

## Resume after PC restart — 2026-10-08

The user requested this handoff before resetting their PC. Stop after saving and
pushing the handoff; resume implementation when they return.

**Repository boundary:** work only in this repository, remote
`git@github.com:absmach/loom.git`, branch `main`. Commit/push instructions apply only
to this repository. Never edit, commit, push, deploy, or attempt cleanup in Atomic,
Airlock or any other repository without explicit repository-specific authorization.
Earlier cross-repository work was outside the user's intended scope. Do not repeat
it or interpret historical integration plans below as permission.

**Completed:** commit `7993fda` on Loom `main` delivers the local Compose stack.
It includes the API/dashboard on one coordinator, PostgreSQL with verified TLS,
an independent deterministic worker, persistent state, explicit migrations,
credential initialization and health checks. Validation: 190 dashboard tests passed
(6 configured exclusions), 3 credential tests passed, existing browser regressions
and restart checks passed, and Compose workflow/approval/persistence checks passed.
One database-timeout/ownership-loss shutdown was recovered by deliberate restart;
the approved workflow remained completed. See the delivery notes below.

**Next slice:** W19 / AF1, A0–A3: workflow authoring and development tools, entirely
inside Loom. Bring this existing milestone forward ahead of HA and external product
integration. This sequencing update supersedes the older infrastructure-first order
where it conflicts; it does not mark the wider roadmap complete.

- Discoverable operation definitions and workflow schemas.
- Structured validation diagnostics with exact source locations.
- A minimal scaffold/validate/test/run/inspect development command surface.
- Coding and non-coding examples with deterministic workers.
- Trusted development-workflow registration in the local Compose host.
- Record the authoring baseline, unsupported cases and fixture/evaluation results
  required by [the A0–A3 plan](agent-authoring-plan.md).

**Finish line:** an agent starts with a fresh example, authors a workflow, fixes a
validation error, executes it and inspects results using documented public
interfaces, without reading engine internals or copying a scheduler. A0 is a short
audit within this batch. Reuse existing builders, validators and service/client
contracts. Full MCP/deployment tooling and A4–A6 remain later work; do not silently
expand this batch or claim all of W19 complete.

After Docker is available again, restart the existing local images from the Loom
repository root:

```sh
docker compose --env-file .local/compose/compose.env up -d --no-build --wait loom worker
python3 scripts/compose.py status
```

Dashboard: `http://localhost:4116/loom`; API: `http://localhost:4117`.
For a fresh checkout or rebuilding, use `python3 scripts/compose.py up` and the
[Compose guide](../../getting-started.md). No authoring implementation has started.

`.local/compose` contains credentials, receipt authority and worker state;
`loom-local_postgres` is the persistent Docker database volume. Both stay local and
out of Git. Preserve them across a machine reset; the Git repository is not a backup
of runtime data or secrets. `/tmp` regression logs may disappear after reboot; the
validation summary above remains versioned. Do not regenerate missing credentials
against an existing database.

## Repository scope — 2026-10-07

Current work is authorized only in this Loom repository. References below to
Atomic, Airlock or other products describe integration requirements, not permission
to edit, commit, push or deploy those repositories. Such work belongs to their
maintainers and requires separate, explicit authorization.

The current Loom-only delivery is [local Docker Compose packaging](../../getting-started.md):
one API/dashboard coordinator, persistent PostgreSQL, an independent deterministic
sample worker, explicit migrations and restart verification. It reuses the existing
service and dashboard foundations; external product cutovers are not its exit gate.

Delivered and locally verified on 2026-10-08: both release images build; all three
runtime containers become healthy; TLS database access and migration/runtime role
separation pass; API submissions execute in the independent worker and remain
unchanged after container recreation. Browser submission, approval and reload pass.
Validation includes 190 dashboard tests (6 configured exclusions), 3 credential
initialization tests, architecture/format checks and the existing five browser
checks, including cold-host restart. Local evidence is retained in
`.local/compose/{smoke-report,browser-report}.json`; regression logs are in
`/tmp/loom-compose-host-check` and `/tmp/loom-compose-browser-regression`.

During concurrent regression execution, PostgreSQL statement timeouts triggered
the configured ownership-loss shutdown. Deliberate restart restored the service
and the previously approved workflow remained completed. Worker health now checks
API readiness as well as its own process; the outage/recreation check passes.
This remains a manual-restart, single-owner local profile, not automatic failover.
The observed recovery is recorded in `.local/compose/recovery-report.json`.

**Status:** Active implementation programme; completed slices and evidence are recorded
below. **Date:** 2026-10-04; updated 2026-10-05 for the central agent-first product goal.
**Historical baseline:** `0cb142b`. **Latest worker slice:** `8f1ea21`.

This is the execution roadmap for both the shared-service backbone and the older
deferred engineering work. It owns sequencing and completion status across those
groups, plus agent-first authoring and operation. The
[backbone plan](backbone-feature-plan.md) retains detailed W1–W11 requirements; the [API coverage ledger](service-api-coverage.md) owns the public
surface checklist. Historical PG/D/UX documents retain their dated evidence.

The programme is complete only when every workstream below has implementation,
documentation and acceptance evidence. An Atomic cutover milestone is an earlier
release gate, not completion of this entire programme. No time estimates are set
before the relevant design and measured work are available.

## Atomic release finish line — 2026-10-07

The remaining S7 scope is fixed:

- Compatibility code: synchronous restore is removed; restored preview reconnect
  uses immutable source and a separate session workspace without legacy leases.
- Live acceptance: replay the reviewed real histories and validate target-provider
  cleanup and usage using the existing qualification tools.
- Rollout and retirement: activate the selected bounded cohort, observe and settle
  its work, drain Atomic-owned jobs, then delete the replaced legacy scheduler,
  reconciler and lease execution paths.

No additional control framework or feature slice is required before these gates.
The current live blockers are the reviewed corpus, target runtime/provider
evidence and cohort account selection. S8, S9, W19 and deferred timezone work are
the broader roadmap below; they are not prerequisites for finishing Atomic S7.

## Current infrastructure batch — 2026-10-05

S2c/S3 were delivered at `0de6567`, with worker presence/tracing, bounded execution
primitives, accounting and fencing. See [S2c/S3 delivery](s2c-s3-delivery.md).

S4 now implements named remote pools, weighted admission, account/application
ceilings, retained session capacity, the independent Airlock adapter and durable
model-usage bridge, bounded maintenance and explicit schedule overlap prevention.
It adds schema 12 and six endpoints, for **73 HTTP operations**. The
[S4 design and qualification record](s4-runtime-admission.md) defines the supported
single-owner, deterministic-runner profile and provider-specific production gates.
Qualification passed for that bounded profile; retained reports identify the exact
Loom and companion Airlock candidates. Production provider rollout remains a separate gate.

S5 implements archive/retention, historical accounting and a controlled restore
profile with an independent recovery authority, plus account quotas and a storage
operator view. Schema 13 and 18 lifecycle endpoints bring the catalogue to **91 HTTP
operations**. See the [S5 design and qualification record](s5-storage-lifecycle.md)
for its original evidence and limits. S6 now implements explicit active-checkpoint
settlement, independent permanent namespace retirement and safe identity expiry,
resumable archive GC, durable drain/readiness, credential rotation and remote operator
controls. Schema 14 and 11 additional HTTP operations bring the catalogue to **102**.
The [S6 delivery record](s6-service-release.md) tracks the source-bound release gates
and measured two-application operating envelope; it does not authorize Atomic cutover.
Production Atomic cutover and dedicated W19 tooling retain their later sequence.

## Central product goal: agents are the primary users

**Agent-first authoring and operation is one of Loom's central and most important
goals.** The [platform PRD](loom-platform-prd.md) defines AF-01–AF-10; the
[agent authoring plan](agent-authoring-plan.md) makes them deliverable as W19.
Agents must be able to discover, create, validate, test, deploy, inspect and revise
workflows through public code/tool contracts without understanding engine internals
or requiring a visual-editor step. Humans retain objectives, policy and oversight.

This remains a foundational product requirement. The owner-confirmed delivery order
is infrastructure first: finish S2c, continue S3–S9 and their integration milestones,
then implement dedicated W19 authoring tools and evaluations. Public infrastructure
contracts must remain suitable for agents throughout; W19 tooling is not an S6/S7
prerequisite. API coverage, an MCP wrapper or a curated human-written example alone
cannot close the agent-first goal.

## Baseline: retain completed work

- The embedded engine already provides fixed DAGs, effects and receipts, explicit
  recovery, budgets, capacity controls, gates, evidence, schedules and authorization.
- PostgreSQL is the only durable runtime. PG-1–PG-8 are closed for their recorded
  scope; [PG-6](../pg6-release-qualification.md) explicitly did not qualify large
  workload tiers/soaks. Do not restart the Mnesia migration or import discarded data.
- Dashboard D1–D6 and UX-01–09 are complete within their documented profiles.
  The October 4 delivery also implements UTC cron and host administration/webhooks.
  They need service integration where applicable, not wholesale reimplementation.
- `loom_server` and `loom_client` expose five application operations: submit, get,
  events, cancel and gate decisions. Seven deterministic tests passed using ETS and
  loopback HTTP. PostgreSQL restart and remote execution are not proven by those tests.
- The main in-process SDK has 51 public function names. The independent client has
  five. The ledger accounts for the other 46 and distinguishes host-only helpers.

The older [embedded backlog](embedded-implementation-plan.md) mixes historical
checkpoints with future work. Its stale PostgreSQL/cron pending statements do not
override newer closure records. Current PostgreSQL recovery instructions are in
[PostgreSQL operations](../postgres-operations.md), not the old Mnesia backup design.

## Current progress after the baseline

S1b–S1e now cover all 51 existing facade methods: 49 HTTP adapters plus two client
subscription consumers. Capability discovery adds one service-only method.
The latest combined batch adds all remaining administration, reporting/measurements,
usage correction, visibility and child-submission methods; explicit service roles;
acknowledged SSE with bounded reconnects; independent command builders; and an
OpenAPI 3.1 request/route catalogue. Responses retain extensible native projections.
See the [API ledger](service-api-coverage.md#s1d-and-s1e-delivery--2026-10-05) for tests
and precise limits. S1f now packages the durable service host; S2a adds the first
remote-worker protocol, independent kit and cold-VM qualification. See the
[service/worker evidence](../service-worker-qualification.md). S2b adds scoped discovery,
independent worker supervision, bounded remote admission and eligible reattachment.
Dynamic fleet presence, tracing and future loop/accounting/lease contracts remain open.
The existing builders, validation, examples and APIs are a foundation for W19; the
new agent development tools and authoring acceptance gates remain planned.

## Architectural decisions carried forward

1. Atomic uses the shared service under ADR 0012. Embedded Loom remains supported;
   both modes share engine guarantees. Clients must not copy scheduling/recovery.
2. Use HTTP/JSON and SSE, with separate application, operator/accounting and worker
   permissions. Complete service capabilities deliberately; do not expose database
   credentials, arbitrary SQL, executable uploads or process lifecycle helpers.
3. Loom owns generic scheduling, capacity, execution budgets/usage and lease grants.
   Products retain meaning, permissions, pricing, Stripe, artifacts, transactional
   mutation checks and business effect receipts.
4. Delivery may repeat. An unknown effect stays uncertain until authoritative
   evidence resolves it. Retransmission preserves identity; retries need explicit
   safety and authorization. Cancellation acceptance is not observed cleanup.
5. Preserve scoped command identities and original budgets across restart, loop
   iterations, retries, migration and recovery. Fences must not go backwards.
6. Start with one active coordinator owner. HA is now explicitly included as later
   W16 work, extending the earlier backbone plan's exclusion; no HA claim precedes
   its design, implementation and partition/failover tests.
7. Use deterministic workers and provider fixtures for engine/service acceptance.
   Shadow comparison cannot duplicate production writes or spend. W19 additionally
   uses separately recorded model-based authoring evaluations; these never replace
   deterministic correctness and recovery evidence.
8. Design public features for agent authors and operators. Ship their schema/catalogue,
   structured diagnostics, composable example and fixture support together. Agent
   tools consume the same public authority and execution contracts as other callers;
   generated text cannot create permissions, reset budgets or prove an external effect.

## Workstreams and acceptance gates

`Partial` means some implementation exists, not that its service release gate passed.
All other rows are planned; dependencies constrain implementation acceptance, not
when design work may begin. Owners are code/repository boundaries, not named people.

| ID / state | Deliverable and owner | Dependencies | Required acceptance evidence |
| --- | --- | --- | --- |
| W1 — Partial | Complete versioned application/operator HTTP contract in `loom_server`; trusted delegation, compatibility and deployable host | Existing SDK | Every ledger family covered, scope/revocation checks, PostgreSQL command replay, bounded errors/cursors and independent consumer |
| W2 — Partial | Remote-worker SDK/protocol and engine lifecycle: registration/routing, claims, acknowledgements, renewal, generation fencing, completion receipts, inspection and observed cancellation | W1 identity/contract baseline | Worker/server crash, partition, duplicate dispatch, lost completion response and stale result; no duplicate accepted fixture effect, no guessed outcome |
| W3 — Implemented bounded profile; qualification in S2c/S3 delivery | Durable bounded loops, checkpoints, signals/human waits and child orchestration in engine/SDK | W2 authority; W5/W6 before effectful acceptance | Restart mid-iteration/wait; late/duplicate signals; repair bound; child join/failure/cancel and explicit budget conservation |
| W4 — Implemented and qualified bounded S4 profile | Named capacity pools, account/application/global ceilings, weighted fairness, rate limits and retained-resource capacity | W2 | Sustained competing accounts meet documented fairness bound; saturation queues; expiry/reconciliation safely recovers capacity |
| W5 — Implemented core ledger; provider integration remains host-owned | Stable-call usage capture, reservations, settlement, token ceilings, unknown-usage policy and policy-service integration | W1/W2 | Concurrent admission respects ceiling; duplicate/out-of-order reports settle once; capture failure is recoverable; deny/expiry/revocation blocks spending |
| W6 — Implemented protocol and PostgreSQL receiver fixture; restore remains W13 | Generic resource leases, monotonic fencing and cross-database revoke/activate handover; product-side transactional enforcement | W2; align recovery with W13 | Stale holder rejected despite still running; lost handover replies reconciled; takeover/restore cannot reactivate old grants |
| W7 — S4 adapter/bridge implemented; provider rollout qualification remains | Airlock worker adapter, durable session mapping, workspace/artifact access, model gateway authority and durable usage bridge | W2/W5/W6 | Coding and non-coding fixtures; worker loss, reattachment, cancelled sessions, lost gateway callbacks and evidence recovery |
| W8 — Maintenance, overlap and timezone scheduling implemented | Maintenance through existing schedules, bounded catch-up, overlap policy and recovery/retention sweeps; local-timezone/DST extension | W1; W2 for remote jobs | Missed/duplicate occurrences and overlap rules; bounded catch-up; deterministic DST skipped/repeated-time cases |
| W9 — Partial | Application/worker identities, delegated scopes, quotas, retention policy and service operations | Identity starts with W1; quotas W4; retention/recovery W12/W13 | No cross-tenant control/read; revocation during work; noisy tenant cannot exhaust another's admitted share; restore isolation |
| W10 — Partial | Connect existing dashboard to complete service observations/actions, spend/capacity/uncertainty and operator roles | W1/W2/W4/W5/W9 | Remote deployment dashboard exercises real scoped data and authorized actions; stale observations never grant authority |
| W11 — Partial | Complete independent client, worker kit, API specification and conformance suite; Atomic single-owner migration/removal | W1–W10 needed by migrated workflows | All applicable ledger capabilities; client/server compatibility; offline shadow; generation/publication cutover; old jobs drained and replaced scheduler removed |
| W12 — Partial: archive/prune delivered; identity expiry deferred | Full archive/retention lifecycle and safe receipt expiry in store/service | W5 accounting and W9 policy; coordinate W13/W14 | Resumable export/verify/archive/prune, authorized archived reads, bounded growth; redelivery cannot re-execute a forgotten accepted effect |
| W13 — Partial: settled-checkpoint controlled restore delivered | Recovery across external stores and controlled rollback/restore beyond existing backup/PITR fixtures | W2/W6; archive compatibility W12 | Restore an older Loom snapshot while newer external effects exist; fence old grants, reconcile missing interval and reopen admission only with evidence |
| W14 — Implemented bounded import/correction profile | Historical accounting import/backfill with provenance, deduplication, corrections and reconciliation | W5/W12 | Import batches resume/replay without double charging, preserve unknowns and original units, reject conflicts; import never starts workflows |
| W15 — Implemented and qualified in the bounded S2c profile | Optional OpenTelemetry instrumentation and propagation under ADR 0008; host-owned exporter configuration | W1/W2 hooks | API → dispatch → worker → downstream trace; restart/retry links; exporter failure/saturation does not change outcomes or leak sensitive payloads; see S2c/S3 evidence for exporter limits |
| W16 — Coordinator failover qualified in ADR 0013's bounded profile | Multi-node coordinator failover and deployment HA with one valid owner per namespace; upgraded worker/receiver fencing | W2/W6/W13; W15 diagnostic support | Kill owner, partition network, reconnect stale owner and fail over database under a specified supported topology; no split-brain acceptance; physical-host and database promotion qualification remain deployment-specific |
| W17 — Expanded ten-minute profile passed in batch 3 | Larger-history/load/soak qualification and documented operating envelope | Single-owner service before first gate; W12/W16 for expanded profiles | Same-candidate throughput/latency/fairness, storage/memory bounds, recovery times and cleanup under published test workload; failures remain failures |
| W18 — Planned | Further product integrations: second independent fixture then Lydian, Synth, Clara and Parallax workflows | W11 shared contracts; each product's prerequisites | Product-specific deterministic acceptance, isolated credentials, one owner per run, removal of duplicated orchestration where migrated |

### W19 — Foundational agent authoring and operation

| ID / state | Deliverable and owner | Dependencies | Required acceptance evidence |
| --- | --- | --- | --- |
| W19 — Planned, central priority | Agent quickstart, discoverable schemas/catalogues, composable SDK authoring, precise diagnostics, deterministic development fixtures, platform CLI/MCP tools, versioned deployment and measured authoring quality; owned across core/SDK/server/client/tools/docs | Dedicated delivery follows infrastructure milestones; W1/W9/W11 for tools/deployment; W3/W5/W6 for new semantics | AF-01–AF-10: clean-repository authoring/development cycle, coding and non-coding examples, two agent-client integrations, no private engine access, no unauthorized effects, fixed evaluation thresholds and retained outcomes |

W19 owns the experience and its measurements; the engine workstreams retain execution
semantics. Its [A0–A6 plan](agent-authoring-plan.md) maps owners, dependencies and
release gates. No new runtime code-upload route or authorization bypass is implied.

## Focused designs before implementation

These are engineering deliverables within the authorized programme, not a blanket
request for another permission round. Resolve routine choices in the design; ask
only when an unresolved product policy or external constraint changes the contract.

- **Agent authoring contract (W19/A0):** audit the common path before adding tools;
  pin definition/schema/version semantics, catalogue visibility, local versus runtime
  validation, structured error paths, tool side effects and deployment boundaries.
  Define clean-repository benchmarks and measure the existing experience. Choose
  numeric usability thresholds before release runs; keep failed attempts visible.
- **Worker state machine:** enumerate claim, dispatch, running, uncertain, terminal
  and cleanup states; define each durable transition, identity, TTL/clock source,
  retry authority, completion receipt and crash window. Never add a second scheduler
  in the application or worker adapter.
- **Loops/waits/children:** compare finite graph expansion with a native loop;
  specify durable checkpoint/version compatibility, iteration versus attempt IDs,
  wait/timeout races, join/failure aggregation, cancellation propagation and shared
  budget semantics. Existing child links are not a join implementation.
- **Accounting:** distinguish execution accounting from product financial billing;
  define usage units, stable call IDs, maximum authorized spend before calls,
  provider reconciliation and unknown usage. An ignored gateway callback is not a
  durable capture point. Budget replenishment must not erase liabilities.
- **Leases/recovery:** specify acknowledged handover across Loom and product stores,
  monotonic epochs/fences and the independent authority needed after database
  rollback. Reading a remote lease before a local write is insufficient.
- **Retention:** define event, payload, artifact-reference, command, effect and usage
  lifetimes separately. Preserve tombstones or reject expired key namespaces;
  deleting receipts must never silently make old commands executable again. Do not
  prune unsettled effects, unresolved grants or financial evidence needed for audit.
- **Historical accounting:** define source format, immutable provenance, unit/rate
  versions, staging, dry-run reconciliation and activation. This is a generic import
  capability, not a requirement to revive discarded Mnesia test data or infer usage
  from logs. Product financial postings remain product-owned.
- **HA:** write a new ownership/failover ADR including database topology, fencing,
  clock assumptions, partitions, upgrade/rollback and supported recovery objectives.
  Multiple HTTP frontends alone do not establish coordinator HA. Multi-region
  active-active is not an implicit requirement of this programme.
- **Scale:** declare workload mix, history cardinality, hardware, concurrency,
  latency/fairness limits, soak duration and recovery objectives before running
  acceptance. Reuse relevant fixtures; report the measured envelope, not guessed
  capacity or retrospective thresholds chosen to pass.

## Implementation sequence

| Stage | Concrete result | Exit gate |
| --- | --- | --- |
| S0 — Inventory and contract | This plan, full API ledger, application/operator/worker boundaries and initial error/version conventions | Every existing method and older deferred category has a destination; no ambiguous completion claims |
| S1 — Complete existing network APIs | W1/W11 adapters and client for discovery/evidence, recovery/bulk, schedules, administration and subscriptions; deployable PostgreSQL host | Ledger coverage and deterministic PostgreSQL HTTP conformance; two independent application clients |
| S2 — Remote execution skeleton | W2, worker SDK, W9 worker identities, W15 tracing and separate-process coding/non-coding examples | Dispatch/heartbeat/completion/cancel/restart/lost-reply evidence; previous M1 closes only after its own gates pass |
| S3 — Agent execution semantics | W3/W5/W6 designs and implementation; Atomic policy fixtures; public SDK/API contracts | Bounded restartable loop, spending limits, deduplicated usage and fenced business effect under failure, expressed and tested through public SDK/API contracts |
| S4 — Runtime and admission | W4/W7/W8; remote fairness, Airlock capture/cleanup and maintenance | No cross-account starvation in declared test; deterministic Airlock recovery, gateway capture and schedule semantics |
| S5 — Storage lifecycle and accounting history | W12/W13/W14, W9 quotas/retention and W10 essential operational views | Archive/prune/replay safety, external-effect-aware restore, import reconciliation and bounded growth |
| S6 — Single-owner service release | W17 workload/soak profile, packaging/upgrades, compatibility, secrets/rotation and runbooks | Reproducible service release with explicit operating limits, independent application clients and all infrastructure prerequisites for Atomic cutover proven |
| S7 — Atomic migration | W11 offline shadow, selected new requests, generation/publication cutover and legacy drain | One durable owner per request; product invariants, effects/cleanup/usage settled; replaced orchestration deleted |
| S8 — Other products | W18; second real application first, then remaining named products | Each product passes its integration gate through public SDK/API contracts; no copied scheduler; reusable coding/non-coding contracts demonstrated |
| S9 — HA and expanded scale | W16 and W17 expanded workload/failure profile | Ownership/failover ADR implemented; partition, restore/upgrade and soak gates pass on the target topology |

After the infrastructure milestones, W19 starts with AF1/A0–A3: discovery,
composition/scaffolding, structured validation, fixture tools and measured authoring.
A4 adds full CLI/MCP and deployment, A5 covers the new execution primitives, and A6
qualifies the complete experience. Agent-friendly public contracts remain a design
requirement during infrastructure delivery; infrastructure completion alone does not
complete W19 or the full programme.

The preceding large implementation batch closed S2c and delivered S3 (W3/W5/W6)
as one integrated result: worker presence and tracing; durable bounded loops, waits
and child orchestration; stable-call accounting; resource leases and fencing. Resolve
the focused designs inside the batch before implementation. Qualify restart, duplicate
and late delivery, cancellation, budget conservation and stale-holder rejection using
independent workers and deterministic product-side enforcement fixtures. Its passing evidence is recorded in the S2c/S3 delivery. S4 supplies the subsequent
capacity/runtime/maintenance work; Atomic cutover and W19 remain later.

S1 families can land together when their contracts and validation fit one batch.
S1c and schedules were combined, followed by all remaining facade APIs and client
consumers/contracts in a second larger batch, at the owner's request.
S3 designs may proceed together,
but do not claim integrated loop/accounting/fencing acceptance before all required
contracts work together. HA design can start earlier; the initial Atomic release
uses the explicitly qualified single-owner profile. Neither S7 nor S8 closes S9.

## Atomic and other repository changes

Loom owns engine, storage, server, client, worker kit, dashboard and conformance
changes. Airlock owns runtime/session and gateway changes required for durable
capture. Atomic owns the client/outbox integration, policy APIs, fenced business
mutations, per-request owner routing and eventual deletion of its old orchestration.

Before editing each additional repository, inspect its current implementation and
local instructions; record integration changes against actual revisions. The older
Lydian/Synth/Clara/Parallax briefs are requirements inputs, not executable current
migration instructions. Each product gets a caller/removal audit and a bounded first
workflow. Preserve unrelated backend, workspace and preview lifecycles.

No production request runs through both owners. Routing rollback affects future
requests; active/uncertain Loom requests remain with Loom for reconciliation.
Legacy draining includes approvals, publication, external effects, usage and cleanup,
not merely an empty worker queue.

## Progress and next implementation batch

- [x] Reconcile current baseline with historical completed/deferred records.
- [x] Inventory all 51 facade functions and supporting/new protocol surfaces.
- [x] Include both W1–W11 and previously deferred W12–W18 with dependencies/gates.
- [x] S1a first slice: document v1 wire/query/error conventions and current API coverage.
- [x] S1a contract: exact scope per trusted credential, explicit service roles,
  capability discovery and versioned OpenAPI request/route catalogue. Native response
  projections remain extensible; richer generated response models can be added later.
- [x] S1b: add run listing and attempt/activity/span/child evidence routes and client
  methods, with authorization, bounds, cursor and error tests on ETS and PostgreSQL.
- [x] S1c: add remaining discovery, recovery, bulk and receipt APIs, with matching
  client methods and ETS/PostgreSQL conformance.
- [x] S1d schedules: registered templates, enable/disable, manual trigger, list/history
  and actor-bound receipts; UTC timing and current native dispatch permissions.
- [x] S1d remaining: capacity/budget/accounting administration with explicit roles and
  native permission checks; measurement/reporting, visibility and child-submission APIs.
- [x] S1e: acknowledged SSE consumers, client command builders, versioned API request
  specification and API-family conformance; independent client packaging verified.
- [x] S1f: packaged PostgreSQL service host, OTP release example, ownership/pool
  shutdown, fresh-VM HTTP command/event replay on disposable PostgreSQL.
- [x] S2a: durable per-attempt worker claim/start, heartbeat, completion replay,
  worker-only identity, cancellation intent and explicit inspection/resume; separate
  coding/non-coding worker VMs; expiry, crash, lost-reply and revocation evidence.
- [x] S2b: scoped global discovery and static operation/version routing, bounded
  independent worker supervision and durable receipt journal, separate remote
  admission, observed cleanup and opt-in coordinator reattachment. See the
  [design and limits](worker-fleet-plan.md).
- [x] Record the owner-approved central agent-first goal in the platform PRD and
  W19/A0–A6 delivery plan, including metrics and release gates.
- [x] S2c: dynamic worker presence/inventory and W15 trace propagation, including
  authority, retention bounds and cold-worker tracing qualification. See
  [S2c/S3 delivery](s2c-s3-delivery.md) for exporter limits and retained evidence.
- [x] S3 (bounded single-owner profile): integrated W3 loops/waits/children,
  W5 accounting and W6 fencing, public contracts and failure qualification.
  Provider/product integration and cross-store restore retain their later milestones.
- [x] S4 (bounded single-owner profile): W4 pools/fairness, W7 Airlock execution
  and usage bridge, required W8 maintenance/overlap prevention, schema 12 and
  public SDK/client/API contracts. See [delivery and qualification](s4-runtime-admission.md).
- [x] AF1 / W19 A0–A3 tooling: clean-repository deterministic baseline,
  discoverable schemas/catalogues, composition/scaffolding, structured diagnostics,
  deterministic fixture harness and minimal discover/validate/test/run/inspect tools.
- [ ] AF-09 reproducible model-based baseline, model budgets and subsequent A4–A6 qualification.

Workers can discover workflows automatically and waiting attempts no longer consume
local execution slots. Restart reattachment preserves original attempt identity and
reservations; expired/uncertain/incompatible attempts still require explicit recovery.
There is no automatic reassignment of uncertain execution. S4 adds bounded weighted
fairness for named pools; production receiver integration remains part of W11. The
W6 fence protocol is implemented.

For each implementation batch, record status, commit, tests, supported limits and
remaining work in the relevant plan/ledger. Keep code, schema, independent client,
docs and tests together where the contract changes. Routine checks remain focused;
S6/S9 explicitly own the larger qualification campaigns. Do not rerun historical
release matrices merely to validate a documentation update.

## Programme completion

This section describes the original wider programme, not the next release gate.
The agreed four-batch release scope at the top of this document takes precedence.

All W1–W19 acceptance gates must have evidence, all applicable API families must be
complete, and the independent client/worker packages must be usable without private
engine access. Atomic and the named product integrations must satisfy their recorded
ownership/removal gates. Archive/import/restore/HA must preserve effects, fences and
accounting. Publish the supported deployment and workload envelopes with remaining
limits; a five-method client, one passing demonstration or an Atomic-only cutover
does not satisfy completion. The AF-01–AF-10 agent-authoring gates must also have
measured evidence: public entry points, working tools/examples, coding and non-coding
consumer workflows, two agent-client integrations, fixed benchmark thresholds and
reported failures. Agent-first usability is a product release criterion.

## S5/S6 delivery checkpoint — 2026-10-05

The combined operational lifecycle/service release is implemented and qualified.
See [S6 delivery and retained evidence](s6-service-release.md): schema 14, 102 HTTP
operations, active-checkpoint closeout, retired-namespace identity expiry, resumable
GC, credential rotation, durable drain/readiness, reviewed remote operator controls,
measured two-application load and the full native/SDK/HTTP/Airlock/release gates.
The supported profile and remaining scale/provider boundaries are explicit.

S7a now adds Atomic's durable request/outbox boundary, transactional receiver,
usage bridge and separate-service offline replay harness through `loom_client`.
See [S7 delivery and remaining gates](s7-atomic-integration.md). The supplied
recordings are synthetic contract fixtures; live pipeline parity is still open.
S7b now implements the product operation entry points, durable evidence and gateway
credit bridge, private workspace caches and ordered publication effects. Its
no-change product path and generic Airlock callbacks have offline coverage;
durable lease recovery, receiver attestations, runtime revocation barriers,
reviewed unknown-call resolution and private conversation checkpoints are also
implemented. Independent packages are pinned and the Docker release builds.
Recorded product parity, real provider cleanup and provider accounting evidence
remain acceptance gates. S7c then owns selected traffic, drain and deletion.
The [operation recovery continuation](../../internal/qualification/s7b-operations/README.md)
qualifies ambiguous prepared-session recovery and accounting across four fresh
Atomic VMs with a Loom outage/restart. A Kubernetes stop observer and live probe
are implemented; live provider qualification and complete real-history replay
remain open. Local tests and full Atomic precommit pass for the recorded candidate.
The [S7c readiness slice](s7c-readiness.md) adds durable isolated cohorts, immutable
profile/version bindings, new-request routing rollback, conservative drain reports,
and generation/publication/restore restart drills. Version-two cohorts cover
publication rollback and durable version restore. The compatibility caller audit
has removed synchronous restore and migrated preview reconnect off legacy leases;
only execution of Atomic-owned jobs still acquires those leases.
Production routing and deletion still require the external evidence above.
The [cancellation and recovery slice](atomic-cancellation.md) adds durable no-start
proof, cleanup-backed reconciliation, explicit retirement after service restart,
worker recovery and settlement of late usage. Its
[qualification record](../../internal/qualification/s7-cancellation/README.md) tracks the
synthetic parity corpus and final local drain; live-history and provider evidence
remain separate gates.
Preserve a durable single owner per request and independently verify product effects,
usage and fencing before moving production traffic or deleting the old orchestrator.
Dedicated W19 authoring tools retain their later sequence.

### S7a retained evidence

[Integration qualification](../../internal/qualification/s7/integration-report.json): 20 tests,
two disposable databases, separate Loom VM, fresh migrations and cleanup.
[Six synthetic replay comparisons](../../internal/qualification/s7/shadow-report.json) matched;
[local checks and baseline failures](../../internal/qualification/s7/local-checks.json) record
the broader results. S7b/S7c remain open; this is not live Atomic migration acceptance.
