# Execution accounting and Airlock integration

Current implementation reference, updated 6 November 2026. This page explains the
contracts behind [runtime admission](../runtime-admission.md), including the
product acknowledgement callbacks added in `bc8f0bf`. It describes `main`, not the
qualification status of an older release or a deployed application.

## Why execution accounting belongs in Loom

An agent can make several model calls during one attempt. Admission needs a bounded
reservation before each call; completion needs verified consumption; interruption
must retain liability even if the application never receives the result. These
concerns share the attempt's identity, lease, authorization, concurrency and recovery
state. Loom enforces them in its durable execution ledger.

Commercial billing has a different owner. The application decides who pays, what
credit or entitlement they have, how currency conversion and markup work, and when
a customer charge is final. Loom does not operate Stripe, store cards, issue invoices,
calculate taxes, choose model prices or determine exchange rates. Execution
accounting is useful even for applications that never sell inference.

| Record or control | Authority and meaning |
| --- | --- |
| Attempt reports, activity and token observations | Host-produced visibility; an observation alone is not verified billing. |
| Runtime bindings and pool grants | Loom tracks permission and capacity for a specific external session; the host proves cleanup. |
| Reservations and stable-call captures | Loom enforces identity, limits, replay and retained liability; trusted policy verifies provider evidence and defines units. |
| Purchases, customer credit and charges | Application ledger and commercial policy, linked to execution receipts by stable identifiers. |

A dashboard usage total is not a customer balance. Closing a payment hold does not
prove that a sandbox stopped. Session cleanup, execution settlement and customer
charging are related but independent facts.

## Component ownership

| Component | Responsibilities |
| --- | --- |
| Loom engine/store | Workflow dependencies and gates, attempts, reservations, token/cost limits, immutable captures, scoped commands/queries and recovery. |
| Server/client | Authenticated application and worker protocols, scoped contexts, claims and bounded worker journals. |
| `Loom.Airlock.Operation` | Bind an attempt to one session, persist provisioning intent, manage execution lifetime and collect completion/cleanup evidence. |
| Airlock and its runner | Provision the execution environment, transfer workspaces, stream processes, enforce runtime/gateway controls and normalize provider usage. Isolation depends on the configured runner. |
| `Loom.Airlock.Gateway` | Reserve before forwarding, persist capture delivery and retry accounting/product acknowledgement. |
| Coding harness or other worker program | Explore, edit, test or perform its assigned task inside the supplied environment. Loom does not implement the program's reasoning loop. |
| Host application | Assignments, workflows, model routes, credentials, entitlements, pricing, customer balances, artifacts and verification of domain results. |

The optional Airlock adapter uses the independent HTTP client, not native engine
or store internals. Airlock is not a dependency of the generic engine or dashboard.
Other execution adapters can use the same worker contracts. Loom Code is an optional
coding application, not a mandatory harness for every Airlock session.

## Session lifecycle

A worker claims and starts an admitted attempt. The adapter derives a deterministic
session ID and journals intent, then sends `runtime_prepare` before provisioning.
After creation it records `runtime_bound`. Commands carry the original
`workflow_id`, `attempt_id` and `claim_id`; the guest cannot supply trusted authority.

A handler may supply a command plan (`prepare/1`, `result/3`) or a callback plan
(`prepare/1`, `perform/3`). The adapter owns execution lifetime, renewal, cancellation
and deadline handling. The handler owns domain success and durable product evidence.
See [configuration](../runtime-admission.md#independent-airlock-package).

Cleanup requires observed evidence for the exact session. A successful stop request,
expired heartbeat or missing worker is insufficient. A completed attempt can retain
its pool grant until its session is confirmed stopped. Recovery inspects existing
bindings; it does not rerun commands or provision replacement sessions to resolve
ambiguity. The development Host runner provides no sandbox isolation. Production
Firecracker/Kubernetes behavior needs qualification on the actual deployment.

## Model-call lifecycle

One attempt can contain multiple independently identified provider calls. Airlock
allocates each call ID before admission. Trusted policy resolves its original worker
binding, validates the request and defines worst-case consumption. Loom must
acknowledge the reservation before the gateway forwards the provider request.

```mermaid
sequenceDiagram
    participant A as Airlock gateway
    participant G as Loom gateway adapter
    participant P as Product policy and ledger
    participant L as Loom call ledger
    participant M as Model provider
    A->>G: prepare_call(attribution and request)
    G->>P: admission(call)
    P-->>G: claim, limits, optional bounded body
    Note over G: Persist reservation intent
    G->>L: reserve_usage(original identity and call ID)
    L-->>G: reservation acknowledged
    G-->>A: permitted bounded request
    A->>M: provider request
    M-->>A: response and usage evidence
    A->>G: capture_call(report)
    G->>P: settlement(report)
    P-->>G: verified tokens, units and receipt
    Note over G: Persist capture command
    G->>L: capture_usage(same call ID)
    L-->>G: exact immutable settlement
    G->>P: settled(reservation, capture), if configured
    P-->>G: durable idempotent acknowledgement
    Note over G: Remove capture outbox entry
```

This is not exactly-once provider delivery. The provider, Loom, adapter journal and
application database do not share a transaction. Recovery preserves uncertainty
and retries accounting, never inference.

## Native stable-call contract

`Loom.Workers` and `Loom.Client.Worker` expose the following commands. Each carries
`workflow_id`, `attempt_id`, `claim_id` and `call_id` in the authenticated scope.

| Command | Additional fields | Contract |
| --- | --- | --- |
| `reserve_usage` | `max_tokens`, `max_microunits` | Requires the original live started claim, unexpired lease, current execution permission and room under attempt/call and ancestor token limits. Exact replay returns the reservation. |
| `capture_usage` | `tokens`, `microunits`, `receipt_ref` | Requires an existing call, matching attempt/claim/worker and current capture authorization. Exact replay is idempotent; a different settlement conflicts. |
| `usage_status` | none | Returns the authorized call's reserved/settled state and retained settlement. |

The call key contains scope and call ID. An existing ID cannot be rebound to different
work, and a worker cannot consume another worker's claim. Capture of incurred usage
does not require the old execution lease to remain live, but it still requires
current worker authority. Revocation blocks new effects without erasing old liability.

Unresolved calls contribute their reservation; settled calls contribute verified
consumption. Once an attempt has call records, its final accounting uses that ledger
rather than adding another aggregate worker charge. Final capture and terminal
completion preserve the same usage, including when the completion envelope reports
zero. Verified consumption above reservation is recorded as an overrun, not clipped.

Unknown calls retain liability. Tokens and monetary units are distinct controls.
Values are nonnegative integers up to 9,007,199,254,740,991; there are at most 128
calls per attempt. Loom does not define the currency of a microunit. The host must
use consistent units across operation reservations, workflow limits, instance budget
and capture. Do not mix USD and EUR integers without an explicit policy conversion.

## Trusted gateway policy

Start a `Loom.Airlock.Gateway` with a persistent usage journal and a policy module.
Use `Loom.Airlock.GatewayHost` as Airlock's `host`, `durable_host` and fenced
`attempt_authorizer`, with `require_fence: true`, or implement equivalent wiring
with additional application attribution. GatewayHost's legacy non-durable reserve
path refuses forwarding. The guest does not receive a Loom worker credential.

| Callback | Responsibility |
| --- | --- |
| `binding(attempt_id)` | Resolve original claim identity and current worker client for fenced checks. `Loom.Airlock.Operation.binding/3` reads the retained session journal. |
| `admission(call)` | Return `{:ok, %{client: worker_client, identity: claim, max_tokens: n, max_microunits: n}}` only after product authorization/request validation. Optional binary `request_body` supplies the bounded request to forward. |
| `settlement(report)` | Return `{:ok, %{tokens: n, microunits: n, receipt_ref: ref}}` from verified evidence, or `:unknown`. Provider verification/conversion is the host's responsibility. |
| `client(reservation)` | Resolve a current worker credential for redelivery, including after session journal pruning. Do not persist credentials in the reservation. |
| `settled(reservation, capture)` — optional | Return `:ok` after an idempotent durable product update. Runs after Loom confirms the exact capture. Failure retains the capture outbox. |
| `rejected(reservation)` — optional | Acknowledge a definite no-start admission rejection. Failure retains a rejection entry for retry. Ambiguous transport failures do not invoke this callback. |

`capture_call` returning `:ok` may mean capture is durably queued, or unknown usage
still retains its reservation. It does not prove a customer charge is final. The
`settled` callback acknowledges the product update; the application may additionally
require observed execution cleanup before billing.

The host must retain a durable single-use call identity and prevent a second provider
forward after the original call leaves the adapter journal. Native idempotent
reservation alone does not deduplicate provider requests. To recover a crash between
receiving a report and enqueueing capture, persist the verified report first and
replay its accounting later. Never reconstruct a model request as an accounting retry.

## Failure and recovery behavior

| Failure | Required behavior |
| --- | --- |
| Ambiguous reservation reply | Keep the intent and product hold; do not infer no effect or replay inference. |
| Definite reservation rejection | Do not forward; record no-start through the optional callback and retry its acknowledgement if needed. |
| Missing/incomplete provider usage | Keep reservation and uncertainty; obtain authoritative evidence. Missing does not mean zero. |
| Loom unavailable during capture | Retain the exact capture command and retry the same identity. |
| Loom captured but product acknowledgement failed | Retain the outbox; repeat idempotent capture and product acknowledgement. |
| Product callback committed but its reply was lost | Repeat the callback using the same call/receipt identity; product updates must be idempotent. |
| Execution authority revoked | Block new calls; capture old incurred usage only with current worker capture permission. |
| Sandbox cleanup uncertain | Retain runtime capacity independently of usage settlement; inspect/stop the original session and verify evidence. |
| Journal full or unavailable | Refuse admission; never evict unresolved records to create space. |

`drain/1` retries captures and pending rejection acknowledgements, never provider
requests. `Loom.Airlock.Maintenance` can run as a normal durable scheduled operation
with `overlap: forbid` and coalescing misfires. It processes pages of 16 session
entries and 16 usage entries; rotating cursors avoid starvation by unresolved entries.
A host can instead schedule drain in its existing bounded worker loop. Session
receipts are pruned only after service-confirmed completion and stop.

Each journal is bounded to 128 entries and 16 MiB. Use separate persistent session
and usage journals with exclusive service/worker ownership. Prompts, request bodies
and credentials are not stored in the gateway outbox. Journals sync before atomic
replacement, but do not promise filesystem-independent directory durability. Losing
a journal does not erase Loom reservations or justify releasing customer credit.

## Application-owned accounting policy

A consuming application implements the gateway policy against its own authorization
and persistence model. It defines consistent accounting units, verifies provider
reports and correlates its records with the original call and receipt identities.
If it uses `settled/2`, it must persist the acknowledgement idempotently before
returning `:ok`. This is a durable reconciliation boundary, not a distributed
transaction between Loom and the application's database.

Customer-supplied credentials do not determine Loom's accounting policy. The host
must explicitly define which consumption it records and whose liability the units
represent. Token consumption and provider cost remain distinct; an unknown cost
must not be presented as verified zero consumption. Customer pricing, currency,
markup, credit sharing and charge finalization belong entirely to the consuming
application. Its integration-specific conventions should be documented in that
application's repository, not as part of Loom's infrastructure contract.

## Migration, operations and scale

Keep definitions and operation semantics versioned. Retained attempts need their
original contracts and stable worker identities during recovery. Adding accounting
must not reinterpret historical unpriced records or change an existing claim's actor.
Boot configuration does not migrate a persisted instance budget; use the authorized
revision-bound budget API and preserve recorded consumption.

Consumers must document grant upgrades, schema migration, journal backup and admission
rollback. Disabling new accounting admission must not disable capture for existing
work. Restore the original evidence and coordinated stores: restoring Loom alone
cannot undo provider effects or customer charges. See
[service operations](../service-operations.md) and [storage lifecycle](../storage-lifecycle.md).

Scoped authorization and capacity controls support shared services, but do not prove
a production throughput target. Product credit remains application-owned. Thousands
of users require workload, fairness, resource, outage and endurance qualification.

## Source and verification map

| Boundary | Source or executable contract |
| --- | --- |
| Call admission, capture and terminal aggregation | [loom_call_usage](../../apps/loom_core/src/loom_call_usage.erl) |
| Budget administration | [Budget API](../../packages/loom_elixir/lib/loom/budget.ex) |
| Session execution and cleanup | [Operation adapter](../../packages/loom_airlock/lib/loom/airlock/operation.ex) |
| Capture outbox and product acknowledgement | [Gateway adapter](../../packages/loom_airlock/lib/loom/airlock/gateway.ex) |
| Airlock callback wiring | [GatewayHost](../../packages/loom_airlock/lib/loom/airlock/gateway_host.ex) |
| Bounded maintenance | [Maintenance](../../packages/loom_airlock/lib/loom/airlock/maintenance.ex) |
| Concurrent reservations, ceilings, overruns and restart | [Server fleet tests](../../packages/loom_server/test/fleet_test.exs) |
| Actual gateway HTTP with synthetic provider, cleanup and callback recovery | [Airlock integration tests](../../packages/loom_airlock/test/integration_test.exs) |

Use [focused test commands](testing.md#airlock-and-execution-accounting) when changing
these contracts. Deterministic tests do not qualify live payments/providers, production
sandbox isolation or a consumer's deployment. Historical evidence remains in the
[qualification index](qualification/README.md); documentation updates are not new
qualification passes.
