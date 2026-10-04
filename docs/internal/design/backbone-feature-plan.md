# Loom as the backbone for agentic applications: feature plan

**Status:** Proposed plan, not yet accepted as an ADR
**Date:** 2026-10-04
**Related:** [ADR 0009](../decisions/0009-shared-loom-service.md),
[ADR 0010](../decisions/0010-airlock-agent-execution.md),
[ADR 0012](../decisions/0012-atomic-as-loom-service-client.md),
[Loom, Airlock and Atomic](loom-airlock-atomic.md)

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

## Where Loom stands (per its own docs, not re-verified by running it)

Exists: fixed-DAG workflows, registered local operations, explicit effect
classification, durable budget reservations, local capacity slots, attempt
recovery, approval gates, scoped instances, recurring UTC schedules, bulk controls,
an event stream, an Elixir SDK, and a dashboard.

Missing for Atomic-class applications: a network service API, a continuously driven
remote-worker lifecycle, dynamic agent loops, priority/weighted fairness and rate
limits, model-call usage capture with settlement, resource leases with fencing, and
an Airlock execution adapter. These are the work below.

## Requirement map

| Atomic needs today (`orchestration/`, billing) | Loom status | Workstream |
| --- | --- | --- |
| Durable job accepted before acknowledgement, duplicate submission returns same job | Exists locally; no network contract | W1 |
| Attempts, heartbeats, stale-attempt sweep, bounded retries | Exists for local operations | W2 |
| Workers on other nodes claim and execute | Partial: remote submission, not a driven lifecycle | W2 |
| Generate → verify → repair loop with bounded repairs | Fixed DAG only | W3 |
| Cancellation observed durably, with cleanup evidence | Exists; remote reconciliation incomplete | W2 |
| Global and per-account capacity pools, fair claiming | Local slots only; fairness deferred | W4 |
| Time, output and token budgets per run; entitlement ceilings | Money-style budgets exist; token/time limits per run need contract | W5 |
| Per-call model usage, reservations, rating, Stripe standing | Missing as a capture and settlement contract | W5 |
| Per-app mutation lease with fence checked in domain writes | Missing as a general primitive | W6 |
| Airlock sandbox sessions as the execution runtime | Planned only | W7 |
| Recurring maintenance (retention, usage, mail, expired capacity) | Schedules exist, limits low | W8 |
| Multi-tenant scope, app identity, quotas | Logical isolation only | W9 |
| Operator view of runs, spend, queues, stuck work | Dashboard exists; service-wide and spend views missing | W10 |

## Workstreams

Each lists the deliverable, the first acceptance evidence, and its dependencies.
Acceptance means a deterministic test, not a model call.

### W1. Service contract (Loom Server)
Authenticated, versioned commands, queries, durable-cursor events, cancel and gate
decisions over the existing Control, Query and Execution contracts. Idempotent
submission by application-scoped key; changed payload under the same key is
rejected. Scope comes from the authenticated application identity, never from the
request body. Packaged client for Elixir first.
*Evidence:* a separate client submits, observes with reconnect, cancels; duplicate
and forbidden-scope requests behave as specified. *Depends on:* none.

### W2. Remote worker protocol
Worker registration and routing by operation and pool; dispatch acknowledgement;
heartbeat and ownership renewal; durable completion receipts; execution
generations so a replaced worker cannot finish another's work; supervised
inspection and continuation after lost replies; cancellation with observed
cleanup. This replaces Atomic's dispatcher, reconciler and execution lifecycle.
*Evidence:* kill a worker mid-attempt, lose a completion reply, duplicate a
dispatch: exactly one effect is recorded and the outcome is never guessed.
*Depends on:* W1.

### W3. Agent loops as first-class workflows
Bounded iteration (act, verify, repair) with durable progress evidence, a repair
limit that survives restart, child runs, human questions and approvals inside a
loop, and continuation after verified success. Today the engine does fixed DAGs,
so this is the largest engine change. The loop must not reset budgets or create
infrastructure attempts on its own.
*Evidence:* a deterministic generate-verify-repair workflow that stops at its
limit, survives a restart mid-loop, and records each iteration. *Depends on:* W2.

### W4. Capacity and fairness
Named pools (for example generation, build, browser, preview) with global and
per-account ceilings, renewable slots, retained capacity for long-lived resources
such as a preview server, weighted fair claiming across accounts, and rate limits.
Saturation leaves work queued; it is not a failure. Limits are shared across
service replicas.
*Evidence:* two accounts compete for one pool; the lighter account is served
first; a crashed worker's slots return. *Depends on:* W2.

### W5. Budgets, tokens and billing
Loom owns execution-grade accounting: per-run limits on time, output and tokens;
a stable-ID usage-capture API that workers and the model gateway report to;
reservations at admission; settlement; usage facts queryable by application,
account and run; and periodic budget replenishment. Applications keep pricing,
plans, Stripe and entitlement policy, supplied to Loom as admission callbacks.
Duplicate deliveries must never count as new calls, and unknown usage follows an
explicit policy.
*Evidence:* duplicate usage reports settle once; a run stops at its token
ceiling; an entitlement refusal blocks admission. *Depends on:* W1, W2.
*Note:* billing-grade capture may require an Airlock change, because its model
gateway currently ignores callback failures.

### W6. Resource leases and fencing
A general primitive: an exclusive lease on a named resource (for example an app)
with an increasing fence token that the application's own writes check inside its
transaction. This keeps Atomic's proven app-mutation guarantee but moves the
mechanism into Loom for every application. Includes handover so a successor
cannot mutate until the old grant is revoked.
*Evidence:* a stale holder's write is rejected after takeover even if its process
is still running. *Depends on:* W2. *Needs your decision* (see below).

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
Loom feature with raised schedule limits, calendar and DST handling, and
overlap rules. Applications register the work; Loom runs and records it.
*Evidence:* a missed schedule runs once on restart; overlapping runs are refused.
*Depends on:* W1.

### W9. Tenancy and quotas at service level
Application and worker identities mapped to trusted scope and operation
permissions; per-application quotas, retention and archival; bounded history so
the store does not grow without limit; backup and restore of the shared
deployment.
*Evidence:* two applications with separate credentials cannot see or affect each
other; quota exhaustion in one does not starve the other. *Depends on:* W1, W4.

### W11. Client kit and migration
A client library, an operation-registration format, a conformance test suite, and
a shadow mode that runs a request through both paths and compares results. Without
this, cutting over is blind.
*Evidence:* the same Atomic generation produces matching outcomes in both paths.
*Depends on:* W1 to W7.

### W10. Operator experience
Service-wide dashboard for queues, capacity, spend by account and application,
stuck and uncertain work, and an attention inbox with approvals. Mostly extends the
existing dashboard onto W1 to W5 data.
*Depends on:* W1, W4, W5.

## Sequence

1. **M1, walking skeleton:** W1 and W2 with a deterministic workflow, one client,
   one remote worker. Proves the contract end to end.
2. **M2, agent loop and accounting:** W3, W5 and W6. Atomic's generation behavior
   can now be expressed in Loom.
3. **M3, capacity and runtime:** W4, W7, W8. Parity with Atomic's admission,
   fairness and Airlock execution.
4. **M4, Atomic in shadow:** W11. Atomic submits generation to Loom in shadow
   mode; results are compared; no user-visible change.
5. **M5, cutover:** new requests are owned by Loom; legacy jobs drain; delete
   the replaced orchestrator. Includes W9 and W10 for operations.
6. **M6, second application:** a small independent client on separate credentials.
   This proves Loom is a backbone and not an Atomic-only service.

Estimating effort here would be a guess. The Atomic orchestrator is about 3.3k
lines, and Loom's engine and SDK about 20k, so W3 and W5 are the largest unknowns.

## Recommendation: use embedded Loom to dogfood while the server is built

Atomic is Elixir, and the engine supports embedding today. Running Atomic on an
embedded instance from M2 gives early feedback on W3, W5 and W6 against real
generation traffic before the network layer is finished. The service contract in W1
must be the same API surface, so nothing is thrown away. ADR 0012 did not choose
this path for Atomic; this plan proposes revising that.

## Decisions I need from you

1. **Embedded first for Atomic, or wait for the server?** I recommend embedded first.
2. **Leases (W6): general primitive in Loom, or stays in Atomic?** You said you want
   everything generic in Loom, so I have planned it that way. This revises the
   current design doc, which keeps leases in Atomic.
3. **Billing split (W5):** Loom owns usage capture, reservations and settlement;
   Atomic keeps plans, Stripe and entitlements. Confirm that line.
4. **Transport for W1:** HTTP/JSON plus server-sent events, or gRPC. I would start
   with HTTP/JSON.

## Risks

- W3 changes the engine from fixed DAGs to loops, which touches the core guarantees
  (budgets, recovery, effects). It needs its own design review before building.
- Billing-grade usage capture crosses into Airlock and may need a change there.
- Atomic requires one VM for managed workspaces today. Moving generation does not
  change that, and this plan does not remove it.
- Multi-node coordinator failover is not in this plan. One coordinator owner per
  deployment remains.
