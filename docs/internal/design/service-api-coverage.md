# Service API coverage ledger

**Status:** Implementation checklist, 2026-10-04; baseline `0cb142b`.
**Owner plan:** [Complete implementation programme](loom-completion-plan.md).

There are 51 distinct public function names in the main `Loom` facade, excluding
its two lifecycle delegates. This is a function inventory, not a promise of 51
separate HTTP routes. Subscriptions need client behavior as well as transport;
builders and transactional helpers must retain their proper execution boundaries.
Thirty-three methods currently have server routes and HTTP client implementations;
18 facade methods remain pending. `events` supports sequence/limit paging and the
optional type filter; subscription consumers remain pending. Submission supports
optional authorized session correlation.

## Existing facade inventory

`Implemented` means an adapter/client exists and passes the application HTTP
suite on ETS and PostgreSQL; it does not imply full service/remote-worker release
qualification. `Pending` means the engine capability still needs its network
contract and client coverage. Role labels specify target boundaries;
every action must retain the native permission and current scope checks.

| Capability | Intended caller | SDK functions | Network/client coverage |
| --- | --- | --- | --- |
| Submission and lineage | Application | `submit`, `submit_child` | Implemented: `submit`; Pending: `submit_child` |
| Run controls and approvals | Application | `cancel`, `decide_gate` | Implemented: `cancel`, `decide_gate` |
| Recovery and delayed retries | Authorized application/operator | `retry`, `resume`, `reconcile`, `cancel_effect`, `schedule_retry`, `cancel_retry` | Implemented: all six |
| Bulk controls and receipts | Authorized application/operator | `bulk_cancel`, `bulk_retry`, `bulk_result` | Implemented: all three |
| Discovery and summaries | Application/operator, filtered by authority | `get`, `list`, `sessions`, `aggregate`, `attention`, `history`, `event_feed`, `scheduled_runs` | Implemented: all eight |
| Schedules and receipts | Authorized application/operator | `create_schedule`, `set_schedule`, `trigger_schedule`, `schedule`, `schedules`, `schedule_history`, `schedule_result` | Implemented: all seven |
| Capacity administration | Operator; never implicit application authority | `capacity`, `set_capacity`, `capacity_result`, `outstanding_capacity`, `set_outstanding_capacity`, `outstanding_capacity_result` | Pending: `capacity`, `set_capacity`, `capacity_result`, `outstanding_capacity`, `set_outstanding_capacity`, `outstanding_capacity_result` |
| Budget administration and corrections | Authorized accounting/operator | `budget`, `set_budget`, `budget_result`, `correct_usage` | Pending: `budget`, `set_budget`, `budget_result`, `correct_usage` |
| Attempt evidence | Application reads; authorized producer writes | `report_attempt`, `attempt`, `attempts`, `spans`, `child_runs`, `activity`, `measurements` | Implemented: `attempt`, `attempts`, `spans`, `child_runs`, `activity`; Pending: `report_attempt`, `measurements` |
| Events and subscriptions | Application/operator | `events`, `subscribe`, `subscribe_activity` | Implemented: `events`; Pending: `subscribe`, `subscribe_activity` |
| Execution/service visibility | Authorized operator/application reads | `executors`, `resources`, `telemetry` | Pending: `executors`, `resources`, `telemetry` |

## Supporting modules and new contracts

| Surface | Required treatment |
| --- | --- |
| `Loom.Instance`, `Loom.Postgres`, lifecycle delegates | Host deployment only: no public arbitrary process start, pool credentials, migration or SQL endpoint |
| `Loom.Workflow`, `Loom.Schedule`, `Loom.Capacity`, `Loom.Budget`, measurement builders | Add engine-independent client builders where useful; preserve validation, exact reviewed revisions and stable IDs |
| `Loom.Authorization` | Server-side current authority; never send executable callbacks or trust caller-supplied context |
| `Loom.Operation` | Worker SDK behavior plus versioned registration/routing, claim/acknowledgement, renewal, completion and reconciliation contracts (W2) |
| `Loom.Activity`, `Loom.Span` | Scoped worker evidence reporting bound to an authorized attempt/generation; observation is not completion or billing proof |
| `Loom.Effects`, `Loom.Outbox` | Remain host transaction/delivery helpers; network adapters expose idempotent business commands and receipts, not arbitrary SQL or closures |
| `Loom.ServiceResources`, `Loom.ExecutorInventory` | Trusted publication/observation protocols; stale inventory never grants execution authority |
| `Loom.Telemetry` | Authorized observations and host export; optional OpenTelemetry added by W15 |
| `Loom.Testing` | Conformance fixtures and client test helpers; no public service endpoint |
| New worker authority/completion APIs | W2; distinct worker permissions and fence checks |
| New loop, signal/wait and child orchestration APIs | W3; durable progress, explicit cancellation and budget semantics |
| New pool, usage and lease APIs | W4/W5/W6; separate admission/accounting/mutation grants |
| Archive, restore, import and failover administration | W12/W13/W14/W16; restricted operator workflows with their own receipts and preconditions |

## Completion checklist for each API family

- [ ] Define method/path, versioned schema, response bounds and stable error mapping.
- [ ] Specify principal type, trusted scope resolution and action-specific permissions.
- [ ] Preserve command identity, payload conflicts, reviewed revisions and receipt reads.
- [ ] Preserve query pagination, cursor binding/expiry, filtering and redaction.
- [ ] Add server adapter through public engine contracts and independent client methods.
- [ ] Add SDK/client builders where callers would otherwise duplicate protocol logic.
- [ ] Test success, unauthorized/cross-scope access, malformed input, replay/conflict,
  unavailable service and lost response as relevant to that family.
- [ ] Exercise stateful semantics over PostgreSQL; add restart evidence when state survives restart.
- [ ] Update versioned API reference/OpenAPI, examples, coverage status and test evidence.

For subscriptions, additionally implement SSE consumption, explicit cursor persistence,
reconnect/backoff, cancellation, bounded buffering and expired-cursor recovery. The
current client only polls JSON event pages. Automatic command retry must preserve
its original identity and scope; never turn a network retry into a new execution.

## Contract decisions required before widening access

1. Select a trusted account/resource delegation mechanism. Existing credentials
   resolve to one exact scope; a body field cannot become authority.
2. Separate application, operator/accounting and worker credentials. An application
   token must not acquire instance-wide budget or capacity administration by default.
3. Keep the initial exact-scope idempotency namespace explicit. If a future API adds
   application-wide keys, specify persistent resolution and compatibility for existing
   receipts before switching; do not silently change workflow identities.
4. Specify client/server compatibility, optional capabilities, unknown fields, versions
   and deprecation rules. Pin immutable workflow versions and replay requirements.
5. Keep workflow registration declarative and trusted; no runtime executable uploads.

## S1b delivery evidence — 2026-10-04

Implemented `list`, `attempt`, `attempts`, `activity`, `spans` and `child_runs`,
with strict typed query decoding and bounded error details. See the
[HTTP v1 reference](../../../packages/loom_server/API.md). Existing events also
reject duplicate/unknown query fields instead of silently choosing one value.

Validation: 11 ETS/HTTP tests passed (the PostgreSQL-only test excluded); all 12
passed on PostgreSQL, including retained attempt/span evidence and submission replay
after an instance restart. The isolated fixture was removed successfully.
Runner: `python3 scripts/check_postgres_server.py --output <new-directory>`.
Local evidence: `/tmp/loom-server-api-pg-20261004-1/report.json`, with base revision
`0cb142b` and working-tree source SHA-256
`1f4736906d5c7a2d8f1001bf3d8c34f23a32d66b7bd731347e6c26501557a53d`.
This is application API evidence, not fresh-VM/database failover or remote-worker
recovery qualification. The evidence directory is local and may be ephemeral.

This evidence records the earlier S1b slice; the following batch extends its coverage.

## S1c and schedule delivery — 2026-10-04

Implemented 22 additional server/client methods: six discovery queries, six recovery
commands, three bulk command/receipt methods and seven schedule methods. Session
correlation and per-run event type filters extend existing methods. Fixed schema
keys become native atoms; arbitrary JSON input keys remain strings. Unknown fields,
including nested bulk target fields and POST query parameters, are rejected.

Recovery retains native safety/revision checks. Bulk results preserve partial outcomes,
actor identity and current read authority; reads never advance pending work. Schedules
resolve trusted immutable registrations and preserve native UTC timing, replay and
current dispatch authority. This adds no new worker lifecycle, timezone or overlap model.

Validation: 21 ETS/HTTP tests passed (two PostgreSQL-only tests excluded); all 23
passed on PostgreSQL. Tests cover recovery safety, exact replay/conflicts, mixed bulk
outcomes, actor/scope isolation, malformed fields, session authority, revoked recurring
dispatch and schedule/bulk receipt replay after an instance restart. Server/client
compilation with warnings as errors, formatting and architecture checks also passed.
The disposable PostgreSQL fixture was removed successfully.
After ExUnit reported success, pool teardown logged a Pooler starter trying to
return a connection to the stopped test pool. This shutdown diagnostic did not fail
the suite or cleanup; it is not evidence about runtime failover behavior.

Local evidence: `/tmp/loom-server-controls-pg-20261004-1/report.json`, with base
revision `ecf4cb7e6ce02c0b7519a49744b734f0ee1f1fbf` and working-tree source SHA-256
`08e19cb6e3932ccd7d519704402d33ffe9d6c5e47a97dc88d47cfcc0f41c05b5`.
This directory may be ephemeral. These are deterministic local HTTP and instance
restart checks, not fresh-VM failover, remote-worker recovery or Atomic cutover evidence.

Next: capacity/budget/accounting administration, remaining evidence/visibility APIs,
child submission and subscription consumers. Scope delegation/operator credential
topology, capability negotiation, client builders and OpenAPI remain pending. Worker
APIs require a separate W2 implementation.
