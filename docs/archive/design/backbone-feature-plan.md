# Loom as the backbone for agentic applications: feature plan

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

**Status:** Active programme; S2c/S3 and S4 delivered; S5/S6 qualified within the bounded single-owner profile; S7a boundary and S7b product adapters implemented; live migration acceptance remains open
**Date:** 2026-10-04
**Programme:** [Complete implementation roadmap](loom-completion-plan.md) — owns
sequencing across this W1–W11 plan, older deferred W12–W18 work and central W19
agent authoring/operation. The [platform PRD](loom-platform-prd.md) owns AF-01–AF-10.
**API checklist:** [Service API coverage](service-api-coverage.md) — all 52 facade
functions, supporting modules, new worker contracts and independent client coverage.
**Related:** [ADR 0009](../../internal/decisions/0009-shared-loom-service.md),
[ADR 0010](../../internal/decisions/0010-airlock-agent-execution.md),
[ADR 0012](../../internal/decisions/0012-atomic-as-loom-service-client.md),
[Loom, Airlock and Atomic](loom-airlock-atomic.md)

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

## Goal and principle

Loom is the infrastructure that agentic applications such as Atomic build on.
Anything an agentic application needs that is not specific to its product belongs in
Loom: running and recovering work, agent loops, capacity and fairness, budgets and
token accounting, leases and fencing, scheduled maintenance, and operator visibility.
An application keeps only its domain: what a request means, who may do it, what
"verified" means, and what a business effect is.

**Test for every feature:** if a second agentic application would have to write the
same thing, it is Loom's job. Atomic's orchestrator is the first requirements
source; it is not the design. Where Atomic code is too specific, Loom provides the
general mechanism and Atomic supplies policy.

### Central product goal: agent authors and operators

Agents are the primary users of Loom's workflow authoring and operational interfaces.
Making workflows maximally easy for them to create, validate, test, deploy, diagnose
and evolve is a foundational requirement, alongside reliable execution. Humans own
intent, product policy and oversight. The common path must work through public code
and tools without private engine knowledge or a mandatory visual-editor step.

The [platform PRD](loom-platform-prd.md) defines this goal; W19's
[delivery plan](agent-authoring-plan.md) supplies schemas/catalogues, SDK ergonomics,
precise diagnostics, fixtures, CLI/MCP tools, deployment contracts and measured agent
acceptance. Dedicated W19 tooling follows the infrastructure milestones. Every new
backbone primitive must still ship usable public SDK/API and inspection contracts.
Atomic cutover and the second application exercise those contracts; the measured
agent development cycle is qualified separately in the later W19 delivery.

## Where Loom stands (source review, 2026-10-04)

Exists: fixed-DAG workflows, registered local operations, explicit effect
classification, durable budget reservations, local capacity slots, attempt
recovery, approval gates, scoped instances, recurring UTC schedules, bulk controls,
an event stream, an Elixir SDK, and a dashboard.

At the preceding S2b release, the service and independent client covered all 51 main SDK methods and seven
worker methods (57 HTTP operations including capabilities). The packaged PostgreSQL
host and separate worker VMs have explicit recovery and opt-in remote-only
reattachment profiles. Workers discover scoped work, renew independently of callbacks,
retain command/effect receipts and use bounded remote admission. See the
[API ledger](service-api-coverage.md) and [qualification record](../service-worker-qualification.md).

S2c–S6 subsequently delivered dynamic worker presence/tracing, bounded loops,
named-pool fairness, stable call capture/settlement, fenced resource handover and
the Airlock adapter within their recorded profiles. S7a adds Atomic's delivery and
offline replay boundary. Actual product-operation extraction, compatible Airlock
integration and production cutover remain separate S7b/S7c qualification gates.

## Requirement map

| Atomic needs today (`orchestration/`, billing) | Loom status | Workstream |
| --- | --- | --- |
| Durable job accepted before acknowledgement, duplicate submission returns same job | Authenticated durable service and cold-VM replay qualified | W1 |
| Attempts, heartbeats, stale-attempt sweep, bounded retries | Local and remote attempts; expired effects retain uncertainty | W2 |
| Workers on other nodes claim and execute | Scoped discovery, supervised callbacks, durable completion and eligible reattachment | W2 |
| Generate → verify → repair loop with bounded repairs | Bounded native loops, waits and child workflows qualified | W3 |
| Cancellation observed durably, with cleanup evidence | Durable cancel intent, runtime cleanup evidence and explicit reconciliation qualified | W2 |
| Global and per-account capacity pools, fair claiming | Named remote pools and weighted claims implemented in bounded S4 profile | W4 |
| Time, output and token budgets per run; entitlement ceilings | Run bounds and per-call reservations/capture qualified; Atomic credit integration remains S7b | W5 |
| Per-call model usage, reservations, rating, Stripe standing | Stable call capture/settlement qualified; Atomic pricing bridge implemented, live gateway wiring remains S7b | W5 |
| Per-app mutation lease with fence checked in domain writes | Loom handover primitive qualified; Atomic SQL receiver implemented, workspace integration remains S7b | W6 |
| Airlock sandbox sessions as the execution runtime | Independent adapter, usage outbox and runtime bindings implemented; production runner qualification remains | W7 |
| Recurring maintenance (retention, usage, mail, expired capacity) | Recurring schedules and bounded maintenance/recovery/retention qualified | W8 |
| Multi-tenant scope, app identity, quotas | Scoped credentials, quotas and retention qualified in the single-owner profile | W9 |
| Operator view of runs, spend, queues, stuck work | Service queues, capacity, usage and reviewed operator controls qualified | W10 |

## Workstreams

Each lists the deliverable, the first acceptance evidence, and its dependencies.
Execution acceptance requires deterministic tests. Agent-authoring usability additionally
requires the separate W19 model-based evaluation; neither substitutes for the other.

### W1. Service contract (Loom Server)
Authenticated, versioned commands, queries, durable-cursor events, cancel and gate
decisions over the existing Control, Query and Execution contracts. Idempotent
submission by trusted scope and command key; changed payload under the same key is
rejected. The initial adapter preserves the engine's exact application/tenant/resource
namespace. An application-wide key directory across account scopes is deferred;
clients must retain their original trusted scope on redelivery. Scope comes from
the authenticated principal, never from a request-body authority field. Product account/resource selection must be resolved and authorized by the
authenticator; arbitrary input strings confer no authority. Register immutable named
workflow versions through deployment configuration. Packaged client for Elixir first.
Receipt retention must cover the supported redelivery window; expired event cursors
return an explicit error and require snapshot recovery, never silent cursor reset.
*Evidence:* a separate client submits, observes with reconnect, cancels; duplicate
and forbidden-scope requests behave as specified. *Depends on:* none.

### W2. Remote worker protocol
Worker registration and routing by operation and pool; dispatch acknowledgement;
heartbeat and ownership renewal; durable completion receipts; execution
generations so a replaced worker cannot finish another's work; supervised
inspection and continuation after lost replies; cancellation with observed
cleanup. This replaces Atomic's dispatcher, reconciler and execution lifecycle.
*Evidence:* kill a worker mid-attempt, lose a completion reply, duplicate a
dispatch: one accepted effect receipt is recorded by an idempotent, fenced receiver,
and an unproven outcome stays uncertain. Delivery is at least once; Loom cannot
promise exactly-once arbitrary external effects.
*Depends on:* W1.

### W3. Agent loops as first-class workflows
Bounded iteration (act, verify, repair) with durable progress evidence, a repair
limit that survives restart, child runs, human questions and approvals inside a
loop, and continuation after verified success. Today the engine does fixed DAGs,
so first compare bounded graph expansion with a native durable loop construct in
a focused design. Preserve one run budget and distinguish product iterations from
infrastructure retries. The loop must not reset budgets or create
infrastructure attempts on its own.
*Evidence:* a deterministic generate-verify-repair workflow that stops at its
limit, survives a restart mid-loop, and records each iteration. *Depends on:* W2.

### W4. Capacity and fairness
Named pools (for example generation, build, browser, preview) with global and
per-account ceilings, renewable slots, retained capacity for long-lived resources
such as a preview server, weighted fair claiming across accounts, and rate limits.
Saturation leaves work queued; it is not a failure. Limits are shared across
service replicas.
*Evidence:* two accounts compete for one pool; neither starves under sustained
competition, and service follows the configured weights within a specified bound. A crashed worker's
slots return only when expiry/reconciliation makes reuse safe. *Depends on:* W2.

### W5. Budgets, tokens and billing
Loom owns execution-grade accounting: per-run limits on time, output and tokens;
a stable-ID usage-capture API that workers and the model gateway report to;
reservations at admission; settlement; usage facts queryable by application,
account and run; and periodic budget replenishment. Applications keep pricing,
plans, price/rate definitions, Stripe and entitlement policy. Across the service
boundary, use authenticated policy APIs or versioned admission grants with expiry,
revocation and fail-closed behavior, not in-process Atomic callbacks. Loom settles
execution reservations against deduplicated usage evidence; this is not Stripe
settlement or a replacement for the application's financial ledger.
Duplicate deliveries must never count as new calls, and unknown usage follows an
explicit policy.
*Evidence:* duplicate usage reports settle once; a run stops at its token
ceiling; an entitlement refusal blocks admission. *Depends on:* W1, W2.
*Note:* billing-grade capture may require an Airlock change, because its legacy model
gateway ignores callback failures. S4 adds an opt-in durable host contract and
a pre-call stable ID; the Loom bridge persists reports before acknowledgement.

### W6. Resource leases and fencing
A general primitive: an exclusive lease on a named resource (for example an app)
with an increasing fence token that the application's own writes check inside its
transaction. This keeps Atomic's proven app-mutation guarantee but moves the
mechanism into Loom for every application. Includes handover so a successor
cannot mutate until the old grant is revoked.
*Evidence:* a stale holder's write is rejected after takeover even if its process
is still running. *Depends on:* W1 and the W2 authority contract.
Loom owns the generic grant and fence mechanism; the application retains a local mutation-grant record checked in
the business transaction. Remote lease reads or signed tokens alone cannot replace
that check. Specify idempotent revoke/activate acknowledgements and reconciliation
before implementing cross-database handover. Fence counters must survive release,
retention and restore; unknown handover must block a successor.

### W7. Airlock execution adapter
A worker-side adapter that runs operations in Airlock sessions: durable mapping of
attempt to session, workspace transfer, credentials through the gateway, command
and stream evidence, observed stop on cancel. Airlock stays a library under the
worker, not a second scheduler.
*Evidence:* deterministic coding and non-coding operations; worker loss and
cancellation leave no running session. *Depends on:* W2, W5.

### W8. Maintenance and recovery jobs
Atomic runs recovery hooks for capacity, provisioning, mail, retention, usage,
sessions and orphaned objects. Provide durable recurring jobs and sweeps as a
Loom feature with explicit misfire, catch-up and overlap rules. Keep the existing
UTC interval/cron scheduler initially; local-calendar/DST support and raised limits
are separate requirements needing evidence, not prerequisites to migrate maintenance
work. Applications register the work; Loom runs and records it.
*Evidence:* a missed schedule runs once on restart; overlapping runs are refused.
*Depends on:* W1.

### W9. Tenancy and quotas at service level
**Identity, scope isolation and deny-by-default authorization begin in M1.**
Application and worker identities mapped to trusted scope and operation
permissions; per-application quotas, retention and archival; bounded history so
the store does not grow without limit; backup and restore of the shared
deployment.
*Evidence:* two applications with separate credentials cannot see or affect each
other; quota exhaustion in one does not starve the other. *Depends on:* W1, W4.

### W11. Client kit and migration
A client library, an operation-registration format, a conformance test suite, and
a shadow mode that replays recorded inputs, model/tool results and verification
fixtures through both orchestration paths. Shadow workers cannot perform production
business writes, publication or additional paid model calls. Compare transitions,
authority, budget conservation and product invariants, not stochastic text equality.
Persist one orchestration owner per real request before dispatch and preserve it
on retries and rollback.
*Evidence:* deterministic traces preserve the same product invariants; no doubled
effects or charges occur.
*Depends on:* W1 to W7.

### W10. Operator experience
Service-wide dashboard for queues, capacity, spend by account and application,
stuck and uncertain work, and an attention inbox with approvals. Mostly extends the
existing dashboard onto W1 to W5 data.
*Depends on:* W1, W4, W5.

## Sequence

The owner-confirmed sequence finishes S2c and then continues the infrastructure and
integration milestones before dedicated W19 authoring tooling. Agent-first remains
a central design requirement for public contracts throughout. AF1/A0–A3, full tools
and measured authoring acceptance follow infrastructure delivery; they are not
prerequisites for the backbone cutover milestones.


1. **M1, walking skeleton:** W1 and W2 plus W9 identity/isolation foundations.
   Use two independent application credentials from the start, one deterministic
   workflow and one remote worker. PostgreSQL restart, lost replies and uncertain
   effects must be tested before declaring this milestone complete.
2. **M2, agent loop and accounting:** W3, W5 and W6, after focused loop/accounting
   and cross-database fencing designs. Express Atomic's generation policy with
   deterministic fixtures; do not migrate production work yet.
3. **M3, capacity and runtime:** W4, W7 and required W8 maintenance semantics.
   Prove account/global admission, fair service, Airlock cleanup and usage capture.
4. **M4, Atomic in shadow:** W11 offline replay, then selected requests with a
   persisted single owner. Validate product invariants without duplicated effects.
5. **M5, cutover:** operational W9 quotas/retention/restore and essential W10 views
   are release gates before new production requests move. Legacy jobs drain;
   delete the replaced orchestrator only after effects, cleanup and billing settle.
6. **M6, second application:** production-like independent use of the second
   client already exercised in M1; prove generality beyond Atomic's product.

## Implementation decisions

- **Service first for Atomic.** Preserve ADR 0012. Embedded fixtures remain useful
  for engine tests, but embedding Loom into Atomic as an intermediate production
  migration would add another topology without exercising the intended boundary.
- **Leases in Loom, enforcement in the product transaction.** Generic mechanism
  moves to Loom; Atomic retains transactional fences, business preconditions and
  effect receipts. Cross-database handover is an explicit design/acceptance gate.
- **Accounting split.** Loom owns usage evidence, execution reservations and
  settlement. Atomic owns pricing, plans, entitlements, Stripe and business billing.
- **HTTP/JSON and SSE.** Start with versioned routes, strict bounded input and
  authenticated scopes. The first SSE implementation serves finite event pages;
  clients reconnect with `Last-Event-ID`. A persistent stream is an optimization.

## M1 task list and current progress

- [x] Add `packages/loom_server` over public SDK contracts; keep the engine free
  of HTTP dependencies and private service tables.
- [x] Add `packages/loom_client` without an engine dependency.
- [x] Authenticate before parsing commands; derive context from a trusted resolver,
  restrict named workflow versions, retain native authorization on every request.
- [x] Expose idempotent submit, snapshot query, cursor event pages/SSE, cancel and
  revision/evidence-bound approvals; reject changed submissions and scope injection.
- [x] Exercise two identities and deterministic operations over loopback HTTP.
- [x] Implement the first durable per-attempt worker protocol: claim/start,
  heartbeat, completion receipts, separate worker authority and continuous live
  dependency progress. Attempt/generation binding is frozen by the engine.
- [x] Package the PostgreSQL host and OTP release; qualify cold-VM HTTP replay,
  lost completion replies, late evidence, explicit inspection/resume, expiry and
  cancellation intent with independent coding/non-coding worker fixtures.
- [x] Scoped discovery/static operation routing, bounded supervision, opt-in
  reattachment, independent capacity and observed cleanup (S2b).
- [x] Dynamic worker presence and W15 trace propagation (S2c); see [delivery evidence](s2c-s3-delivery.md).
- [x] Add file-backed credential rotation, probes, durable drain, explicit upgrade
  procedure and bounded lifecycle operations (S6). Hosts own their issuer and ingress.
- [ ] Qualify the production identity issuer, ingress, real provider adapters and
  product retention/effect policies during the target deployment integration.

S2c closed the dynamic fleet presence and trace propagation work. The
[qualification record](../service-worker-qualification.md) specifies the earlier
tested crash windows; [S2c/S3 delivery](s2c-s3-delivery.md) and
[S4 delivery](s4-runtime-admission.md) record subsequent evidence. S4 changes the
companion Airlock gateway's opt-in integration contract. Atomic production routing
and legacy scheduler deletion remain later milestones in the
[completion programme](loom-completion-plan.md).

## Risks

- W3 may extend the engine beyond fixed DAGs, touching budgets, recovery and
  effects. Review graph expansion versus native loops before changing the engine.
- Billing-grade usage capture crosses into Airlock and may need a change there.
- Atomic requires one VM for managed workspaces today. Moving generation does not
  change that, and this plan does not remove it.
- Initial service and Atomic cutover retain one coordinator owner per deployment.
  Multi-node coordinator failover is now planned as later W16 work in the complete
  programme; it remains unimplemented and unqualified until that gate passes.

## S7 migration checkpoint

[S7a](s7-atomic-integration.md) adds the Atomic request/outbox boundary, fenced
receiver, usage bridge and offline workflow replay. Its corpus is synthetic and
its operation adapter cannot invoke providers or product writes. This does not
close W11: live generation/verification/publication extraction, compatible Airlock
gateway integration and recorded legacy parity are S7b; cohort cutover, settlement
and legacy deletion remain S7c. S7b now includes one-operation generation and
verification entry points, durable Atomic operation evidence, gateway/credit
admission, private workspace caches and ordered publication effects. Its offline
checks do not close the deployment-evidence and recorded-parity gates detailed in
the S7 design. The dedicated agent-authoring work stays later.
