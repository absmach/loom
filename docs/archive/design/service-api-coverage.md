# Service API coverage ledger

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

**Status:** Existing facade covered, 2026-10-05; historical baseline `0cb142b`.
**Owner plan:** [Complete implementation programme](loom-completion-plan.md).

There are 52 distinct public function names in the main `Loom` facade, excluding
lifecycle delegates. The independent main client adds capability discovery. Two
methods are SSE consumers over existing routes. The catalogue has 105 HTTP operations:
54 application/operator operations including capabilities and authoring, 15 worker commands,
one fleet inventory, four resource-lease operations, two pool operations and
27 lifecycle operations and two minimal health probes. Worker, pool and lease APIs have
separate client/SDK modules. Definition builders and host SQL helpers retain their
own execution boundaries. See [execution primitives](../../execution-primitives.md)
and [runtime admission](../../runtime-admission.md) for the S4 contracts; the
generated OpenAPI and module-by-module conformance test cover both.

## Agent authoring is a separate acceptance requirement

The [platform PRD](loom-platform-prd.md) makes agents the primary authors/operators.
W19's [implementation plan](agent-authoring-plan.md) builds a small common path over
this surface: scoped catalogues, versioned schemas, precise validation, composable
builders, development fixtures and CLI/MCP tools. The 105-operation inventory measures
coverage; it does not qualify agent authoring. Planned discovery/deployment/tool
contracts must be added to this ledger with current authority, compatibility and
conformance checks when they are designed and implemented.

## Existing facade inventory

`Implemented` means an adapter/client exists and passes the application HTTP
suite on ETS and PostgreSQL; it does not imply full service/remote-worker release
qualification. `Pending` means the engine capability still needs its network
contract and client coverage. Role labels specify target boundaries;
every action must retain the native permission and current scope checks.

| Capability | Intended caller | SDK functions | Network/client coverage |
| --- | --- | --- | --- |
| Submission and lineage | Application | `submit`, `submit_child` | Implemented: both; independent child submissions remain distinct from S3 definition-level child joins/cancellation |
| Run controls and approvals | Application | `cancel`, `decide_gate`, `signal` | Implemented: all three |
| Recovery and delayed retries | Authorized application/operator | `retry`, `resume`, `reconcile`, `cancel_effect`, `schedule_retry`, `cancel_retry` | Implemented: all six |
| Bulk controls and receipts | Authorized application/operator | `bulk_cancel`, `bulk_retry`, `bulk_result` | Implemented: all three |
| Discovery and summaries | Application/operator, filtered by authority | `get`, `list`, `sessions`, `aggregate`, `attention`, `history`, `event_feed`, `scheduled_runs` | Implemented: all eight |
| Schedules and receipts | Authorized application/operator | `create_schedule`, `set_schedule`, `trigger_schedule`, `schedule`, `schedules`, `schedule_history`, `schedule_result` | Implemented: all seven |
| Remote named pools | Operator plus native policy | `Loom.Pools.get/configure` | Independent `Loom.Client.Pools`, HTTP, bounded occupancy |
| Runtime bindings | Worker-only credentials plus native policy | `runtime_prepare/bound/status/stopped` | SDK and independent worker client; unique session identity and late cleanup |
| Capacity administration | Explicit operator role plus native policy | `capacity`, `set_capacity`, `capacity_result`, `outstanding_capacity`, `set_outstanding_capacity`, `outstanding_capacity_result` | Implemented: all six |
| Budget administration and corrections | Explicit accounting role plus native policy | `budget`, `set_budget`, `budget_result`, `correct_usage` | Implemented: all four |
| Attempt evidence | Application reads; explicit reporter role plus native policy for reports | `report_attempt`, `attempt`, `attempts`, `spans`, `child_runs`, `activity`, `measurements` | Implemented: all seven |
| Events and subscriptions | Application/operator | `events`, `subscribe`, `subscribe_activity` | Implemented: reads plus bounded acknowledged SSE consumers |
| Execution/service visibility | Native authorized reads; explicit operator role for telemetry | `executors`, `resources`, `telemetry` | Implemented: all three |

## Supporting modules and new contracts

| Surface | Required treatment |
| --- | --- |
| `Loom.Instance`, `Loom.Postgres`, lifecycle delegates | Host deployment only: no public arbitrary process start, pool credentials, migration or SQL endpoint |
| `Loom.Workflow`, `Loom.Schedule`, `Loom.Capacity`, `Loom.Budget`, measurement builders | `Loom.Client.Commands` now builds wire commands from reviewed snapshots; native validation remains authoritative. Definition/graph builders stay host-side |
| `Loom.Authorization` | Server-side current authority; never send executable callbacks or trust caller-supplied context |
| `Loom.Operation` | Worker SDK behavior plus versioned registration/routing, claim/acknowledgement, renewal, completion and reconciliation contracts (W2) |
| `Loom.Activity`, `Loom.Span` | Scoped worker evidence reporting bound to an authorized attempt/generation; observation is not completion or billing proof |
| `Loom.Effects`, `Loom.Outbox` | Remain host transaction/delivery helpers; network adapters expose idempotent business commands and receipts, not arbitrary SQL or closures |
| `Loom.ServiceResources`, `Loom.ExecutorInventory` | Trusted publication/observation protocols; stale inventory never grants execution authority |
| `Loom.Telemetry` | Authorized observations and host export; optional OpenTelemetry added by W15 |
| `Loom.Testing` | Conformance fixtures and client test helpers; no public service endpoint |
| Worker authority/completion APIs | S2a/S2b implemented: seven worker methods, scoped discovery, durable claim/start/renewal/completion, supervised receipt recovery and opt-in reattachment. S2c adds bounded presence/inventory and tracing; S3 adds usage and resource fencing |
| Loop, signal/wait and child orchestration APIs | Implemented bounded definitions, native signal and deterministic child joins with ancestor budgets; see S2c/S3 delivery evidence |
| Pool, usage and lease APIs | W5/W6 stable-call reservation/capture/status and prepare/activate/release are implemented; S4 adds W4 named pools/fairness and worker runtime binding contracts |
| Archive, restore and import administration | S5: 18 `Loom.Lifecycle` / `Loom.Client.Lifecycle` contracts, strict HTTP schemas, current native authority and durable command receipts; see [storage lifecycle](../../storage-lifecycle.md) |
| Failover administration | W16 remains planned; controlled restore is a single-owner settled-checkpoint profile |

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
current client implements these through bounded acknowledged SSE pages. Commands
are not automatically retried; manual replay must preserve original identity and
scope, never turning a network retry into a new execution.

## Current contract decisions and remaining deployment work

1. Credentials resolve to one exact trusted scope; hosts issue/resolve account/resource
   authority. Body/query scope selection is rejected. Broader cross-scope delegation
   requires a separately designed contract, not an implicit extension of this API.
2. Application, operator, accounting and reporter service roles are explicit and
   still require native permissions. Workers remain a separate future identity and
   fencing contract. Credential issuance/rotation belongs to the deployment host.
3. Keep the initial exact-scope idempotency namespace explicit. If a future API adds
   application-wide keys, specify persistent resolution and compatibility for existing
   receipts before switching; do not silently change workflow identities.
4. `/v1/capabilities`, strict request schemas, extensible response projections and the
   OpenAPI 3.1 document define compatibility. Clients check features before using new
   options; older servers can return 404. Projection response types remain extensible
   rather than exhaustively typed. Workflow versions and replay identities stay pinned.
5. Workflow registration remains trusted deployment configuration; no runtime executable uploads.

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

The remaining facade work identified at this checkpoint is delivered below. Worker
APIs still require a separate W2 implementation.

## S1d and S1e delivery — 2026-10-05

The larger combined batch closes all 18 remaining facade entries, adds capability
discovery, and supplies engine-independent command builders. Explicit trusted
`operator`, `accounting` and `reporter` roles gate sensitive routes in addition to
native policy. Default application principals gain no new sensitive route authority.
Shared settings preserve actor/scope-bound receipts and do not restore old limits
on replay. Reported counters remain separate from verified accounting corrections.
Child submissions retain native atomic lineage and independent workflow semantics.

Subscriptions consume bounded SSE pages, deliver one unacknowledged page at a time,
allow only subscriber acknowledgements, monitor subscriber death and cancel in-flight
reads. Transient GET failures use capped exponential reconnects; final errors and
retention gaps stop for explicit application recovery. Command requests disable
OTP's `Retry-After` retry behavior. Successful streamed pages are capped at 1 MiB;
non-success response buffering remains handled by OTP. Clients persist their own
processed cursor and deduplicate replay.

The [OpenAPI 3.1 document](../../../packages/loom_server/priv/openapi.json) has 50
HTTP operations and two named subscription consumers. Request schemas specify
fields/types/bounds, while success projections remain extensible objects with detailed
native semantics in the API reference. A contract test compares the complete facade,
independent client and published route inventory. The generator supports `--check`.

Validation: 36 tests passed in the ETS HTTP/contract profile (three PostgreSQL-only
tests excluded); all 39 passed on PostgreSQL, including durable administrative,
attempt-report and usage-correction replay after instance restart. The independent
client's two builder/parser tests passed without engine dependencies. Formatting,
warning-free compilation, architecture boundaries, generated-spec freshness and
OpenAPI standards validation passed. The disposable database was removed successfully.

Local evidence: `/tmp/loom-server-complete-api-pg-20261005-2/report.json`, base
revision `8926827ff294f80ac59d61bfbb37ecfd08c430a8`, source SHA-256
`502661da974979b4275f95c4221eab6903fe43f231dea96a808085bf35c54e7b`.
The initial `-1` run failed because the new restart fixture declared reported
measurements with no counters; the corrected fixture reports an explicit zero, and
the OpenAPI contract now records the native status/counter rule. Both fixtures were
cleaned up. Evidence directories are local and may be ephemeral.

The next batch is S1f: a packaged PostgreSQL service host, credential/deployment
configuration and separate-process consumer/restart qualification. Then S2 builds
remote-worker ownership, heartbeats, fencing and durable completion. This batch
does not change storage schemas or qualify fresh-VM/database failover, worker loss,
Atomic cutover, named capacity pools or provider billing.


## S1f and S2a delivery — 2026-10-05

The service now has a packaged PostgreSQL host and release example. Six separately
permissioned `POST /v1/worker/*` operations cover `pending`, `claim`, `start`,
`heartbeat`, `complete` and `status`. Native actions use the `worker_` prefix;
claim/start/renew also check the original application's execute/retry/repair grants.
Worker-only credentials cannot access application/admin routes. Capabilities expose
`worker_methods` independently of the existing main-facade `methods` list.

Mailboxes and receipts share the durable attempt record, with no new SQL schema.
Live completion advances dependencies. Worker expiry/cancellation/coordinator loss
preserve uncertainty; late completion retains evidence for explicit inspection and
resume. A recorded result is not proof of cleanup or verified accounting. Current
host policy remains authoritative. See the [worker HTTP contract](../../../packages/loom_server/API.md#remote-worker-protocol)
and [qualification evidence](../service-worker-qualification.md).

Global fleet discovery, routing, automatic reattachment, supervision and trace
propagation were deferred from S2a; the S2b section below records delivery and the
remaining S2c work. The original first profile uses known workflow IDs,
fixed 30-second leases and the existing local capacity slots while awaiting results.

## S2b delivery — 2026-10-05

Added `discover` in both worker clients and `POST /v1/worker/discover`, taking bounded
operation/version filters and a candidate keyset cursor. Native scope and per-action
permissions remain authoritative. There are now 57 HTTP operations, seven worker
methods and the independent `Loom.Client.Worker.Runtime` supervisor.

The runtime discovers dependencies without application-provided workflow IDs,
journals identities/intents/results under an exclusive OS lock, renews independently
of callback execution and restores only receipt inspection after an interrupted
execution intent. Remote admission has its own finite durable ceiling, while overall
capacity/budget reservations still apply. Cooperative cancellation can settle observed
cleanup. Opt-in reattachment restores compatible live remote workflows using the same
attempts; expired/uncertain/incompatible work retains explicit recovery.

Schema 10 adds indexed remote candidate/held-reservation projections and frozen
schema-9 backfill. See the [S2b design](worker-fleet-plan.md) and updated
[qualification record](../service-worker-qualification.md). Dynamic fleet presence,
tracing, fairness, loops, stable-call accounting and resource fencing remain planned.

## S5 lifecycle contracts

`status`, `policy_get`, `policy_set`, `archive_prepare`, `archive_prune`,
`archive_read`, `archive_list`, `retention_candidates`, `import_open`,
`import_chunk`, `import_preview`, `import_activate`, `history_correct`,
`history_list`, `restore_status`, `restore_begin`, `restore_reconcile`, and
`restore_open` use `/v1/lifecycle/<action>`. All have independent client methods.
`Loom.Client.Retention.sweep/2` composes the public contracts with a bounded cursor.
`Loom.RecoveryAuthority.initialize/3` is trusted host setup, without a public endpoint.
The lifecycle API adds no executable uploads, SQL endpoints or caller-selected scope.
See [S5](s5-storage-lifecycle.md) for qualification and remaining profile gates.

## S6 operational contracts

Nine additional `/v1/lifecycle/<action>` operations have matching native and
independent client methods: `restore_preview`, `restore_settle`, `scope_status`,
`scope_retire`, `scope_expire`, `service_status`, `service_configure`,
`archive_gc_preview`, and `archive_gc_prune`. Together the lifecycle family has
27 operations. `Loom.Client.Service.live/1` and `ready/1` cover `/health/live` and
`/health/ready`; these deliberately return minimal unauthenticated booleans.
The complete generated catalogue contains **105 HTTP operations**. Contract tests
compare exported client functions, methods and routes against the OpenAPI catalogue.
Host-only helpers include `Loom.Service.ready?/1` and the file-backed
`Loom.Server.Credentials` resolver. Custom independent recovery adapters must support
scoped admission and retirement; incompatible adapters are rejected at boot.

See [service operations](../../service-operations.md) for fields, deployment and
recovery procedures and [S6](s6-service-release.md) for qualification evidence.

AF1 adds `authoring_schema`, `authoring_catalogue` and `validate_definition` through
`Loom.Client`, backed by `Loom.Authoring` SDK contracts. Validation is a read-only
POST without command identity; submission optionally binds the reviewed definition
digest. Generated response models cover catalogue/diagnostic envelopes.
