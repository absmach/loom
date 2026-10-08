# Embedded native contracts, version 1

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

**Package boundary update:** Coding is now the separate [Loom Code application](../../../packages/loom_code/README.md).
The generic instance rejects `profile => coding`. References below to the former
coding profile describe the pre-extraction arrangement; see [ADR 0005](../decisions/0005-loom-code-application.md).

**Status:** Native validation, instance isolation and structured workflow facades implemented.
The [Elixir SDK](../../../packages/loom_elixir/README.md) and independent consumers
are implemented. Local effects use flushed intentions and conservative suspension;
transactional lifecycle commits and explicit asynchronous outcome inspection are implemented.
Verified cancellation, local host fences, budgets, explicit continuation/retry and
delayed retry schedules are implemented under the profiles documented below. Production
remote delivery/fencing and accounting/history lifecycle work remain pending.
Fixed-DAG repair guards now consume host progress evidence under the contract below.
**Date:** 2026-09-17
**Plan:** [Embedded implementation backlog](embedded-implementation-plan.md)

`loom_protocol` defines pure validators for the first native Erlang/Elixir
boundary. These maps contain no storage records or process references. They are
pre-release contracts: publishing the SDK will establish their compatibility
policy. The legacy standalone coding API has been removed.

## Calling convention and trust

Each native facade takes an explicit instance reference, host-built context and
command/query as separate arguments. Instance references stay inside the VM;
serializable envelopes carry `instance_id`. Context contains `schema_version`,
`scope: {application, tenant, resource}` and `actor: {id, authority_ref}` (all shown
as object fields). The host resolves identity and current authority. Shape checking
cannot authenticate an actor, a receipt, a scope or a worker.

`loom_protocol:validate(Type, Value)` returns `{ok, Value}` or:

```erlang
{error, #{schema_version => 1, code => invalid_input,
          path => [scope, tenant], reason => required}}
```

Schema keys and enum values are fixed atoms, shared directly with Elixir. Opaque
`input`, `output`, `answer` and event `data` use JSON values: maps with UTF-8 binary
keys, proper lists, UTF-8 binaries, numbers, `true`, `false`, `null`. No arbitrary
atoms, records, tuples, functions, PIDs or references. Future wire decoders must
map a fixed vocabulary; never create atoms from incoming strings.

Every schema is strict: unknown fields fail. All fields below are required unless
marked optional. IDs/version names are nonempty UTF-8 binaries of at most 256 bytes.
Digests are 64 lowercase hexadecimal bytes. `schema_version` must equal `1`.
Revisions and cursors are nonnegative integers; generations start at one.

## Implemented envelopes

All rows include `schema_version`.

| Type | Additional fields |
| --- | --- |
| `context` | `scope`, `actor` as described above |
| `definition` | `name`, `definition_version`, `policy_version`, `limits`, `steps`; optional `admission_policy` (`fail` default / `suspend`) |
| `submission` | `command_id`, `host_run_id`, `definition`, `input` |
| `question_answer` | `command_id`, `workflow_id`, `expected_revision`, `question_id`, `question_revision`, `answer` |
| `gate_decision` | `command_id`, `workflow_id`, `expected_revision`, `gate_id`, `candidate_digest`, `evidence_digest`, `policy_version`, `decision` (`approve`/`reject`), `receipt_ref` |
| `cancel` | `command_id`, `workflow_id`, `expected_revision`, `reason` (up to 4096 UTF-8 bytes) |
| `create_schedule` | `command_id`, `schedule_id`, `definition`, `input`, `interval_ms` (1,000..31,536,000,000), `start_at_unix_ms`, `timezone` (`"UTC"`), `misfire` (`skip`/`coalesce`), `misfire_grace_ms` (0..interval−1), `enabled`, nonblank `reason` |
| `set_schedule` | `command_id`, `schedule_id`, `expected_revision`, `enabled`, nonblank `reason` |
| `trigger_schedule` | `command_id`, `schedule_id`, `expected_revision`, nonblank `reason` |
| `schedule_get` | `schedule_id` |
| `schedule_list` | `after_id`, `limit` (1..100) |
| `schedule_history` | `schedule_id`, `after_sequence`, `limit` (1..100) |
| `schedule_result` | `command_id`; creating actor's scoped administration receipt |
| `budget_query` | No fields beyond `schema_version`; returns persisted cumulative instance budget/revision/enabled mode |
| `set_budget` | `command_id`, `expected_revision`, `budget_microunits` (0..9,007,199,254,740,991 or `null` to disable), nonblank `reason` (up to 4096 UTF-8 bytes) |
| `budget_result` | `command_id`; creating actor’s scoped budget receipt |
| `outstanding_capacity_query` | No fields beyond `schema_version`; returns shared operation admission ceiling/revision |
| `set_outstanding_capacity` | `command_id`, `expected_revision`, `max_outstanding` (0..1,000,000 or `null`), nonblank `reason` (up to 4096 UTF-8 bytes) |
| `outstanding_capacity_result` | `command_id`; creating actor's outstanding-limit receipt in this scope |
| `capacity_query` | No fields beyond `schema_version`; returns shared local worker ceiling/revision |
| `set_capacity` | `command_id`, `expected_revision`, `max_workers` (0..1024), nonblank `reason` (up to 4096 UTF-8 bytes) |
| `capacity_result` | `command_id`; creator-bound receipt in the current scope |
| `bulk_cancel` | `command_id`, nonblank `reason` (up to 4096 UTF-8 bytes), `targets` (1..20 distinct workflow ID/expected revision maps) |
| `bulk_retry` | `command_id`, nonblank `reason` (up to 4096 UTF-8 bytes), `targets` (1..20 distinct workflow/revision/step/attempt maps) |
| `bulk_result` | `command_id` of the current actor's batch in the current scope |
| `reconcile` | `command_id`, `workflow_id`, `expected_revision`, `step_id`, `attempt_id` |
| `cancel_effect` | `command_id`, `workflow_id`, `expected_revision`, `step_id`, `attempt_id` |
| `attention_query` | `limit` (1..100); optional kind, cursor, scan/attempt bounds; all-age scoped unresolved issues ([contract](dashboard-attention-inbox.md)) |
| `workflow_get` | `workflow_id` |
| `workflow_list` | `after_id` (empty binary for first page), `limit` (1–100), optional `search` (UTF-8, ≤256 bytes) and `status` |
| `payload` | `value` (bounded JSON, for binding inputs/outputs to digests) |
| `query` | Event-page request: `workflow_id`, `after_sequence`, `limit` (1–500), optional `types` (1–16 event type strings, filtered before pagination) |
| `operation` | `instance_id`, `scope`, `workflow_id`, `task_id`, `attempt_id`, `operation_id`, `operation`, `operation_version`, `generation`, `input_digest`, `deadline_unix_ms`, `input`, `effect`, `max_output_bytes` |
| `result` | `instance_id`, `scope`, `workflow_id`, `task_id`, `attempt_id`, `operation_id`, `generation`, `input_digest`, `outcome`, `output`, optional `receipt_ref` |
| `event` | `instance_id`, `scope`, `workflow_id`, `sequence`, `workflow_revision`, `type`, `at_unix_ms`, `data` |

Operation effects: `read_only`, `billable`, `idempotent_mutation`,
`uncertain_mutation`. Outcomes: `running`, `completed`, `failed`, `cancelled`,
`safely_retryable`, `uncertain`. Timestamps are positive Unix milliseconds.
A deadline is validated structurally here; expiry belongs to execution admission.

`validate_result(Operation, Result)` compares the instance, full scope, workflow,
task, attempt, operation identity, generation and input digest against the supplied
engine envelope. It bounds encoded output and requires a receipt reference for
completed mutations. The engine must supply the **current** envelope; this pure
function does not look up current state or establish receipt authenticity.

### Graphs and limits

Operation steps have `id`, `kind: operation`, `dependencies`, `operation`,
`operation_version`, `input`. Gate steps have `id`, `kind: gate`, `dependencies`,
`policy`. Steps have unique IDs; dependencies must exist, be unique and form an
acyclic graph. Topology validation is generic and independent of any product planner.

`validate_definition(Definition, RegisteredOperations)` additionally requires each
operation name/version pair in the trusted allowlist, such as:

```erlang
[{<<"fixture.draft">>, <<"1">>}, {<<"fixture.review">>, <<"1">>}]
```

A submission's embedded definition gets the same topology validation. Registry
and host policy checks must follow before admission; schema validity grants no
execution rights. Capability manifests/adapter registration APIs remain pending.

A definition has 1–256 initial steps. Limits require `max_steps` (1–1024),
`max_attempts` (1–100), `max_duration_ms` (1–604800000), `max_output_bytes`
(1–1048576), `max_cost_microunits` (0–9007199254740991). The initial graph must fit
`max_steps`. Runtime enforcement, reservations and graph-change commands are later
slices. Dynamic expansion must allocate fresh step IDs, preserve completed work,
revalidate topology, consume persisted limits and pass current authorization in
one conditional transition. No model output can directly change the running graph.

Every complete envelope is bounded to 1 MiB after canonical JSON encoding,
16384 traversal nodes and depth 24. Payload object keys are at most 256 UTF-8 bytes.
Integers stay within ±9007199254740991; floats use native OTP JSON encoding.
Encoded string escaping counts toward the byte limit.

### Digests and command identity

`digest(Type, Value)` validates and hashes:

```text
SHA256("loom-native-v1:" + type_name + ":" + canonical_json)
```

Canonical JSON recursively sorts keys by UTF-8 bytes, encodes schema atoms as
strings, uses no whitespace and uses OTP JSON string/number encoding. This is a
native v1 scheme, not RFC 8785/JCS. `1` and `1.0` are distinct. An OTP upgrade must
preserve vectors or introduce an explicit scheme migration; remote clients must
not assume an arbitrary JSON encoder produces the same bytes.

Pinned vector for `query`:

```json
{"after_sequence":0,"limit":50,"schema_version":1,"workflow_id":"run"}
```

Digest: `9f0a42ee34715a8e5f6b97c7254dc98eefbbb1db67a875fe9767c15bdc4750ea`.

Command deduplication will key by instance, trusted scope and command ID, then
compare the canonical command digest. Same key/same digest returns the recorded
outcome; same key/different digest returns a conflict. Those transactions and
receipts are not implemented by the validator.

## Lifecycle specification for the next slices

These are required execution semantics, not implemented state transitions in this
module. The current coding state machine remains in place during extraction.

| From | Trigger | To / invariant |
| --- | --- | --- |
| Proposed definition | Current host authorization, validation and limits admit it | Admitted workflow; admission and command receipt commit together |
| Ready step | Dependencies satisfied; capacity, authority and budget reserved | Running attempt with persisted operation intent and generation |
| Running attempt | Matching completed result | Completed step; mutation completion requires a verified host receipt |
| Running attempt | Explicit safe-to-retry outcome | Retry waiting; new attempt only within persisted limits |
| Running attempt | Unknown effect outcome / worker loss | Reconciling; no blind retry of a possibly committed effect |
| Running attempt | Unrecoverable failure | Failed; dependent work cannot run |
| Gate reached | Candidate, evidence and policy fixed | Waiting for a decision bound to this gate occurrence |
| Waiting gate/question | Current authority and matching decision/answer revision | Advance or reject; stale decisions leave state unchanged |
| Active workflow | Cancellation request | Cancelling; stop admission, reconcile active effects |
| Cancelling | All active work settled | Cancelled; uncertainty must stay visible until resolved |
| All required work completed | Acceptance conditions satisfied | Completed |

Completed, failed, rejected and cancelled are terminal; a new run needs a new
identity. A late or stale result cannot reopen a terminal run. Polling `running`
does not mean completion, and `uncertain` never means safely retryable. Lifecycle
errors will distinguish conflict, stale revision/result, forbidden, not found,
limit exceeded, unavailable and unsupported version; the current pure validator
only returns `invalid_input` with a specific reason.

Event cursors are scoped to a workflow within an instance and trusted scope.
Queries select sequences strictly greater than `after_sequence`, in ascending
order, with a bounded page. Sequence allocation, state revision, events, pending
effects and command receipts must commit atomically. Reads and subscriptions
require current authorization; notifications only prompt durable catch-up.
Snapshot/list projections are defined below. Atomic event publication and SDK
subscriptions are implemented. Opt-in [event retention](event-history.md) preserves
command audit/receipts while expiring query events. `cursor_expired` and `cursor_ahead`
include `oldest_cursor` and `latest_cursor`; snapshots/event pages expose the pinned
window as `event_history`. Clients explicitly refresh after expiry.

## Shared deterministic fixture

Source: [`test/fixtures/embedded_workflow.term`](../../../test/fixtures/embedded_workflow.term).
Tests already consult this file directly; Elixir can use `:file.consult/1` without
translating its definition. It contains draft → review → acceptance gate, pinned
operation/policy versions and finite limits. Input confirmation occurs in the
host before submission. No repository, model or paid provider is required.

The read-only executor harness in `loom_workflow_tests` exercises these modes:

| Mode | Deterministic behavior / expected observation |
| --- | --- |
| Immediate | Draft returns `draft-v1`; review returns matching evidence; host approval completes |
| Delayed | A supervised draft worker waits for an explicit test signal; reads/cancel remain responsive |
| Rejected | Host rejects the exact gate occurrence; run becomes rejected |
| Failed | Draft fails; review and gate never execute |
| Cancelled | Cancel during delayed draft; worker terminates before the run settles cancelled |
| Uncertain | A read-only fixture reports an unresolved outcome; run suspends without retry |

These tests execute the unchanged graph end to end. Returning `running` from an
operation also suspends in this slice; durable asynchronous acceptance, effect
cancellation and safe continuation remain slice 08 work. Explicit outcome inspection
is implemented separately below. The delayed fixture waits inside a
supervised worker; it does not simulate a durable remote callback protocol.

## Extraction and storage migration

| Current code | Destination / responsibility |
| --- | --- |
| `loom_protocol`, graph topology, scheduler/task lifecycle, capacity, generic context and notifications | Engine; thread explicit dependencies through existing processes |
| `loom_api` | Control / Events and Query facades; preserve standalone delegates during migration |
| `loom_store`, Mnesia backend | Engine-private persistence and atomic transition implementation |
| Git/merge services, Markdown planning, coding review/acceptance rules, shell/CLI adapters | Optional coding profile |
| TUI and standalone CLI startup | Standalone composition root |
| `packages/loom_elixir` | Implemented SDK → engine only |
| `packages/loom_dashboard` | Planned UI → SDK + Phoenix/LiveView |
| `examples/dashboard_host` | Planned host → SDK + dashboard |

No engine dependency may point to the dashboard, a product, or the optional coding
runtime. Store/core have separate Mix build entry points; the SDK consumer build
excludes coding applications and the root native compile hook. Remaining coding
helper source extraction follows the incremental profile migration.

The initial explicit store handle is `loom_store:open(InstanceId)`, with Mnesia
configured by the host. Scoped records use fixed tables, keys containing instance
and logical table, an index on that namespace, and independent instance counters.
No Mnesia table or atom is created per instance. Existing standalone tables retain their
layout; opening another instance neither clears them nor changes backend config.
Incompatible scoped table layouts fail to open. This is logical in-process
isolation, not an authorization boundary against arbitrary host code.

The scoped store now provides `transaction(Handle, Fun)`,
`commit(Handle, Conditions, Writes, Events)` and `capabilities(Handle)` internally.
Conditions compare complete prior records (or require absence); a conflict writes
nothing. Event IDs are allocated within the same transaction. Transaction callbacks
must use store operations only: Mnesia may retry them. Host authorization, worker
invocation and process messages remain outside retryable callbacks.

Mnesia uses synchronous transactions followed by `mnesia:sync_log()` before returning
an acknowledgement. Nested operations participate in the outer transaction. Public
workflow/attempt/event reads use coherent transactions after current authorization.
The qualified profile is one local node with host-owned `disc_copies` storage and
an intact directory/node identity. Tests abruptly halt a VM after an acknowledged
commit and inside an uncommitted transaction, then verify records, intents, receipts,
events and counters in a fresh VM. This is not power-loss, replicated-failover or
storage-loss qualification. The host must provide the filesystem durability it needs.

ETS serializes access to each handle and stages writes until callbacks succeed.
It reports `durable => false` and `acknowledgement => memory`; it offers no recovery
from process/VM loss. Mnesia reports `durable => true` and
`acknowledgement => local_sync_log` for the profile above.

Scoped schema version 1 has an explicit per-instance marker. Opening an unversioned
instance backs up existing data to `loom-before-schema-1-*.backup` in the Mnesia
directory, converts supported legacy generic tuples atomically, preserves scope/IDs
and repairs the counter floor from retained events/attempts. Unsupported versions,
malformed records and incompatible physical tables fail closed. Backups must succeed
before migration. Stop old writers before upgrading; mixed-version writers and online
migration are not supported. Existing standalone tables are preserved;
[offline generic import](standalone-import.md) now copies supported layouts into an
empty scoped instance while preserving the original instance ID and scope. It never
rebinds receipts or converts coding-product records. Keep backups under host
retention policy; opening an already-upgraded instance does not create another backup.
[Backup/restore qualification](backup-restore.md) now covers full quiescent scoped
backups, host receipt/fence tables, restored schema upgrades and counter preservation.
Standalone import has its own qualification; arbitrary historical rollback remains
unsupported.
Never erase persisted projects to make a new layout fit.


## Implemented instance lifecycle

`loom_instance` is now a host-owned supervisor. It starts an independent context
service, notification service, capacity manager, dynamic project supervisor and
recovery worker. It reuses the current project/task/scheduler/coordinator modules.
Those modules receive explicit stores and service references, including in repair,
review, clarification, acceptance, logging and cancellation paths.

An OTP host can include an instance in its children:

```erlang
loom_instance:child_spec(#{
    id => <<"clara">>,
    storage => mnesia,
    capacity => #{max_workers => 4}
})
```

Mnesia is the default. `storage => ets` explicitly selects ephemeral development
storage: unnamed tables belong to the instance supervisor, survive service
restarts and disappear when that supervisor stops. Starting `loom_store` or
`loom_core` alone creates no default workflow instance and does not initialize or
clear the standalone store. The `loom` standalone composition root explicitly
initializes its legacy store and named coding services.

Startup rejects malformed IDs, unknown instance options, unsupported storage,
invalid capacity/budgets and malformed notification settings. Instance dependencies
override any similarly named options inside trusted `project_options`; callers
cannot accidentally select the default store through a project option. Project
options are internal profile configuration. `profile => embedded` is the default;
`profile => coding` explicitly selects the existing record-based coding lifecycle.
The standalone composition remains coding by default. Registry, policy, profile and
instance dependencies come from root options and override `project_options`.

Each configured instance ID identifies a storage namespace. Hosts must give
independent instances different IDs and run one active owner per durable namespace;
`child_spec/1` supplies the corresponding child ID to the host supervisor. Multi-node
ownership fencing is later durability work. No isolation guarantee protects against
arbitrary trusted code inside the same VM accessing another store handle.

Service references resolve through a protected ETS lookup table owned by the
instance supervisor. A child restart replaces its PID in that table. Children do
not synchronously query a supervisor that may be waiting for them to stop. An
instance uses `one_for_all`: loss of context/capacity restarts dependent workflows,
recovers costs and reconstructs open projects using existing task reconciliation.
Other instances continue running. This does not implement automatic effect recovery
or power-loss qualification. Explicit outcome inspection is described below.

The existing coding MCP bridge carries the issuing context process locator along
with its capability. Requests still validate that capability; a stale locator fails
without falling back to a default instance. This trusted-node transport detail is
separate from the native v1 public maps above.

`dependencies/1`, `service/2` and record-based `start_project/3` are internal
extraction helpers, exercised by `loom_instance_tests`. They are not the planned
public Control API or Elixir SDK. Use the native facades below for structured
workflows, or their Elixir SDK wrappers. See the [SDK guide](../../../packages/loom_elixir/README.md)
for named supervision, installation, subscriptions and consumer qualification.


## Implemented native APIs

These are in-process, pre-release APIs. Every method returns `{ok, Map}` or
`{error, #{schema_version => 1, code => Code, ...}}` for protocol/lifecycle errors.
The instance reference is a host-supervised PID. The host constructs context from
its authenticated request; accepting an untrusted client-supplied actor is unsafe.

| Method | Command/query type | Result |
| --- | --- | --- |
| `loom_control:submit(Instance, Context, Command)` | `submission` | Version and opaque `workflow_id` |
| `loom_control:decide_gate(Instance, Context, Command)` | `gate_decision` | Version, workflow/command IDs, `accepted => true` |
| `loom_control:cancel(Instance, Context, Command)` | `cancel` | Same receipt shape; cancellation settles asynchronously |
| `loom_control:create_schedule(Instance, Context, Command)` | `create_schedule` | Durable creation receipt; fixed template and UTC interval |
| `loom_control:set_schedule(Instance, Context, Command)` | `set_schedule` | Revision-bound pause/resume receipt |
| `loom_control:trigger_schedule(Instance, Context, Command)` | `trigger_schedule` | Durable manual occurrence identity; execution outcome is separate |
| `loom_query:schedule(Instance, Context, Query)` | `schedule_get` | Scoped state, revision, cadence and occurrence cursor |
| `loom_query:schedules(Instance, Context, Query)` | `schedule_list` | Authorized scoped schedule page |
| `loom_query:schedule_history(Instance, Context, Query)` | `schedule_history` | Occurrence outcomes, missed counts and authorized workflow links |
| `loom_query:schedule_result(Instance, Context, Query)` | `schedule_result` | Creating actor's scoped receipt; passive read |
| `loom_query:budget(Instance, Context, Query)` | `budget_query` | Durable instance budget/revision/mode; no cross-scope usage |
| `loom_control:set_budget(Instance, Context, Command)` | `set_budget` | Revision-bound budget change; preserves charges and reservations |
| `loom_query:budget_result(Instance, Context, Query)` | `budget_result` | Creating actor’s scoped receipt; never reapplies the budget |
| `loom_query:outstanding_capacity(Instance, Context, Query)` | `outstanding_capacity_query` | Current durable outstanding-operation ceiling, closed flag and revision |
| `loom_control:set_outstanding_capacity(Instance, Context, Command)` | `set_outstanding_capacity` | Revision-bound admission change; existing reservations survive |
| `loom_query:outstanding_capacity_result(Instance, Context, Query)` | `outstanding_capacity_result` | Creating actor's scoped immutable receipt; never reapplies its limit |
| `loom_query:capacity(Instance, Context, Query)` | `capacity_query` | Current shared local worker ceiling, pause flag and revision |
| `loom_control:set_capacity(Instance, Context, Command)` | `set_capacity` | Durable revision-bound worker-limit change; zero pauses new starts, existing work drains |
| `loom_query:capacity_result(Instance, Context, Query)` | `capacity_result` | Current creator's saved receipt; reads/replays never reapply an older limit |
| `loom_control:bulk_cancel(Instance, Context, Command)` | `bulk_cancel` | Frozen batch progress and per-item receipts/rejections; explicit replay continues pending items |
| `loom_control:bulk_retry(Instance, Context, Command)` | `bulk_retry` | Exact-attempt retry admissions and per-item outcomes; current verified evidence and retry limits remain authoritative |
| `loom_query:bulk_result(Instance, Context, Query)` | `bulk_result` | Read-only batch progress, with currently unreadable workflow outcomes withheld |
| `loom_control:cancel_effect(Instance, Context, Command)` | `cancel_effect` | Same receipt shape; request external cancellation of an uncertain attempt, without resuming |
| `loom_control:reconcile(Instance, Context, Command)` | `reconcile` | Same receipt shape; inspect an uncertain attempt in a suspended workflow asynchronously |
| `loom_query:get(Instance, Context, Query)` | `attention_query` | `limit` (1..100); optional kind, cursor, scan/attempt bounds; all-age scoped unresolved issues ([contract](dashboard-attention-inbox.md)) |
| `workflow_get` | Workflow snapshot |
| `loom_query:attempt(Instance, Context, Query)` | `attempt_get` | Bounded evidence for an exact workflow/step/attempt |
| `loom_query:activity(Instance, Context, Query)` | `activity_query` | Bounded, sequenced activity and retention metadata |
| `loom_query:list(Instance, Context, Query)` | `workflow_list` | Version, `workflows`, `next_cursor`, `has_more` |
| `loom_query:events(Instance, Context, Query)` | `query` | Version, `events`, `next_cursor`, `has_more`, `event_history`; explicit cursor expiry/ahead errors |

The [bulk cancellation contract](bulk-cancellation.md) defines separate
`bulk_cancel`/`read_bulk` authority, immutable target binding, partial outcomes and
receipt recovery. The [bulk retry contract](bulk-retry.md) adds distinct operation
identity and exact step/attempt targets through the same bounded dispatcher.
Neither provides an atomic transition across all targets.

`submit` derives identity from instance, full scope and submission command ID.
Identical submissions reuse the run; a different canonical submission under that
key returns `idempotency_conflict`. Operation task IDs also include workflow identity,
so separate runs can reuse logical step names. Gate/cancel receipts are keyed by
command ID within that workflow, independently of submission IDs. Replaying an
identical receipt still requires current authorization. This is serialized local
idempotency; it is not yet a crash-atomic command journal or multi-node fence.

Host startup example (the named host modules must implement the callbacks below):

```erlang
Entry = #{module => host_draft, options => #{}, effect => read_only},
loom_instance:child_spec(#{
    id => <<"clara">>, storage => mnesia,
    authorization => #{module => host_policy, options => #{}},
    operations => #{{<<"draft">>, <<"1">>} => Entry}
}).
```

The registry is immutable instance configuration, keyed by `{Name, Version}`;
entries are exactly `module`, `options` and `effect`. All four protocol effect
classes are accepted. No module name comes from a workflow submission. A policy module
implements `loom_authorization` with:

```erlang
authorize(Action, Context, Resource, PolicyOptions) -> allow | deny.
```

Actions are `submit`, `read`, `list`, `execute`, `complete`, `activity_append`,
`gate_decision`, `cancel`, `reconcile`, `reconcile_complete`, `cancel_effect`, `cancel_effect_complete`, `submit_operation` and `submit_complete`. Resources are the submission; the query for listing; a workflow ID for
reads; the exact operation envelope for execution, activity append and read-only completion; or
workflow ID plus command for decisions/cancellation. Effect completion receives the
envelope with an additional `result` field so the host can verify its receipt. Policy must check current host authority and
receipt authenticity, including exact candidate/evidence bindings for an approval.
No policy, exceptions and any return other than `allow` deny access. The callback
is trusted synchronous host code and must return promptly. Reads and commands are
scoped before policy evaluation; execution/completion use stored submission context
and freshly resolve its authority reference. Logical isolation is not a VM sandbox.

An operation module implements `loom_operation`; the selected callback is `execute/2`
by default or optional `submit/2` with `dispatch => submit` in its registry entry:

```erlang
execute(OperationEnvelope, OperationOptions) -> ResultEnvelope.
```

It runs inside the existing supervised worker, outside the workflow owner. The
engine validates the bound envelope before invocation, compares result identity
and output limits afterward, and rechecks authority and deadline before accepting
completion. Input is `#{<<"workflow">> => SubmissionInput, <<"step">> => StepInput,
<<"dependencies">> => #{LogicalStepId => Output}}`. `input_digest` is the canonical
`payload` digest of that exact value. Review steps are ordinary registered
operations; they do not invoke the coding review coordinator.

Snapshots include version, instance, scope, workflow/host-run IDs, name,
definition/policy versions, revision, status, creation/deadline times and `steps`.
Step rows include logical `id`, opaque `task_id`, kind, dependencies, status and
output. Workflow status is `running`, `waiting_for_approval`, `cancelling`,
`completed`, `failed`, `rejected`, `cancelled` or `suspended`. Step status is
`waiting_dependencies`, `ready`, `running`, `waiting_gate`, `completed`, `failed`,
`rejected`, `cancelled` or `uncertain` (with `created` transiently possible during
bootstrap). List rows contain the same workflow metadata without steps and sort by
opaque workflow ID; the cursor is the last returned ID. New runs may sort before
an existing cursor, so refreshing a live list starts at the empty cursor.

Lists accept optional case-insensitive substring `search` over name, host-run ID
and workflow ID, and an exact workflow `status` filter. Scope/read authorization
and filters are applied before pagination.

Workflow rows also expose `updated_at_unix_ms`, `finished_at_unix_ms` (or `null`)
and `duration_ms`. Duration advances while active/cancelling and freezes on a
terminal/suspended save. Historical terminal records lacking finish metadata show
`null`, never a fabricated duration. Each step exposes `attempt_count` and up to five latest `attempts`, ordered
by attempt number: `attempt_id`, `number`, `status`, `queued_at_unix_ms`,
`started_at_unix_ms`, `finished_at_unix_ms`, `duration_ms`, `log_excerpt` and
`log_truncated`. Missing timing is `null`. Log tails are UTF-8 safe and capped at
`min(1024, output_projection_budget)` bytes; private execution implementation,
process and filesystem fields are not projected. The current executor admits one
attempt only; these fields do not enable retries.

Outputs appear on completed/failed/uncertain steps. Each snapshot value is capped at
`min(4096, 262144 / step_count)` encoded bytes: a larger output becomes `null` with
`output_omitted => true` and `output_digest`; gate candidates use corresponding
`candidate_omitted` and `candidate_digest` fields. Full outputs stay in private
storage. Native full-output/artifact retrieval is not implemented. The dashboard's
optional host-owned artifact catalog links authenticated host routes for a natively
authorized workflow/step/attempt; it does not change result schemas or expose private
engine storage. Hosts must reauthorize each download and enforce artifact ownership.
Whole responses are capped at
1 MiB and return `output_limit_exceeded` if even their projection cannot fit.

`attempt_get` requires `schema_version => 1`, `workflow_id`, logical `step_id` and
`attempt_id`. Workflow scope and native `read` authorization are checked before
looking up the execution; its workflow and task must match. A mismatched or absent
attempt returns `not_found`. The response contains version, workflow/task/attempt
identity, attempt timing/status, operation/version/effect and the exact persisted
`input` and correlated `output`. Each value has a 16384-byte encoded inline limit,
with `input_omitted`/`input_digest` or `output_omitted`/`output_digest` on omission.
`input_available` and `output_available` distinguish missing fields from actual
JSON `null`. Input is not reconstructed for old records lacking an intent. Native
authority references, worker internals and completion receipts are excluded.

The attempt query's `log_excerpt` contains at most the last 16384 captured bytes.
An incomplete leading UTF-8 character is skipped; otherwise invalid text produces
`null` and `log_text_available => false`. `log_captured_bytes`, `log_excerpt_bytes`
and `log_truncated` identify available bytes and truncation. `log_redaction => unknown`
does not assert that legacy captured bytes were redacted. This read contract adds
no append protocol, storage retention, automatic redaction or process streaming.

The separate opt-in **activity contract** accepts `schema_version => 1`,
`kind => log | event`, `level => debug | info | warning | error`, UTF-8 `text` up to
2048 bytes and optional JSON `metadata`; the encoded record is at most 4096 bytes.
Instances configure `activity => #{module => Redactor, options => #{}}`. The
engine injects `loom_activity` into operation options: a one-argument synchronous
callback valid only in the executing worker during that invocation. It verifies an
active workflow/execution and native `activity_append` permission, calls
`Redactor:redact(Record, Options)` and accepts only `{ok, SafeRecord}` or `drop`.
Safe records are revalidated; `drop` stores a content-free withheld notice.
Exceptions or invalid returns deny capture. Hosts own secret/private-reasoning
removal from both text and metadata. Raw records never enter a service mailbox or
storage. Host modules remain trusted in-process code, not sandboxed extensions.

Each attempt's single writer persists one `activity` record in its instance-scoped
store namespace. The record contains sequence state and the most recent 64 entries;
accepted writes are flushed before acknowledgement. After 1024 accepted records,
further capture returns `capture_limit_reached` without further writes. There is no
unbounded producer queue. The scoped Mnesia table layout and execution tuples are
unchanged; the new logical record type is additive. ETS is still ephemeral.
These are per-attempt bounds; no time-based or fleet-wide deletion is introduced.

`activity_query` binds version/workflow/logical step/attempt and requires
`after_sequence >= 0`, `limit` in 1..64. Reads reuse exact-attempt scope and native
read checks. The page contains `entries`, `next_cursor`, `has_more`,
`first_sequence`, `last_sequence`, `gap`, `cursor_ahead`, `retained_limit`,
`capture_limit`, `capture_limit_reached` and `capture_enabled`. Entries add sequence,
capture timestamp and `redaction => applied | withheld`; page identity binds the
attempt. Sequence is independent of workflow revision and survives Mnesia reopen.
An evicted range is explicit, never silently represented as complete. The SDK
subscription sends one unacknowledged page, then resumes authorized polling from
the acknowledged cursor. A new dashboard view reconstructs its bounded retained
window, preserving URL filters/pause mode rather than a durable browser snapshot.

Every gate step supplies its stable `gate_id`, including after a decision, so readers
can correlate retained audit events without deriving identity from current status.
This additive projection requires no stored-state migration. A waiting gate also
supplies `gate_id`, policy, policy version, candidate, evidence
and both digests. Candidate binds direct dependency outputs; evidence binds workflow,
logical step, definition version and policy. Decisions must echo the gate ID,
digests, policy version and current workflow revision, plus an authentic host
`receipt_ref`. Core checks bindings; the policy callback verifies authority and
receipt. Stale revision/bindings and a gate that is no longer waiting cannot advance.
Approval and rejection update the existing task state machine.

Workflow events have consecutive per-workflow revisions as sequences, including
step transitions and attempt admission. Older unrevisioned internal events are
excluded from the native page. Poll with the last
cursor for catch-up. The SDK supplies acknowledged cursor polling through this API; no native push or
remote stream transport is implemented. Relevant
errors include `forbidden`, `not_found`, `stale_revision`, `stale_gate`,
`gate_not_waiting`, `workflow_not_active`, `idempotency_conflict`,
`unsupported_profile`, `unavailable` and `output_limit_exceeded`.

The embedded project tree contains only task, worker and job supervisors, the
project coordinator and scheduler. Repository, merge, planner, coding review,
question, repair and acceptance services are absent. Completed operations satisfy
ordinary dependencies directly; a host gate can block acceptance explicitly.

### Explicit outcome inspection

Suspended attempts can be inspected using optional host `inspect/2` and an authorized
`reconcile` command. Admission checks current scope/revision and commits the command
receipt with the pending inspection. The separate `reconcile_complete` policy verifies
correlated observations and receipts. Jobs are bounded to eight per instance, five
seconds per check and 32 checks per attempt. Restart interrupts pending checks and
never repeats them automatically. Confirmed final outcomes settle the task/attempt;
all checks leave the workflow suspended. No retry/resume or new effect is dispatched.

Public attempt evidence adds `reconciliation`: `supported`, `status`, `outcome`,
`checks`, `limit`, `requested_at_unix_ms`, `checked_at_unix_ms` and sanitized `error`.
Check status is `not_checked`, `checking`, `checked`, `failed` or `interrupted`.
Absent outcomes/times/errors are `null`. `reconcile` authorization receives workflow
ID plus command; `reconcile_complete` receives the original envelope plus result.
See [outcome inspection](effect-reconciliation.md) for identity pinning, receipts,
error states, lifecycle guarantees and remaining D3 work.

External cancellation uses separate `cancel_effect` / `cancel_effect_complete`
authority and optional host `cancel(Envelope, Request, Options)`, where `Request`
contains the durable `command_id`. The original adapter must advertise support.
Cancellation intent persists before dispatch and remains separate from verified
outcome evidence. `completed` can win a cancellation race; `cancelled` requires a
receipt proving the host fenced future acceptance. Timeouts/restarts never imply
stopped effects. One accepted cancellation is allowed per attempt; retries replay
the receipt, and explicit inspection resolves a lost response. It shares the
32-action attempt ceiling and eight concurrent recovery jobs with inspection.

`reconciliation` also projects `action`, `cancellation_supported`, and
`cancellation_requested_at_unix_ms` (null before request admission). The `checks`
counter includes both inspection and cancellation. External cleanup is untracked,
and durable external fences remain the host's responsibility. See the linked
recovery contract for lifecycle and fixture qualification boundaries.

### Remote submission adapters

Registry entries optionally select `dispatch => submit` (default `execute`). The
selected mode is pinned with the adapter. The optional `submit/2` callback runs in
a supervised linked job bounded to five seconds and the original deadline, after
committing the original intent. It requires fresh `execute` and `submit_operation`
authority; `submit_complete` verifies the correlated response/receipt.

The result schema adds optional `remote_ref` (opaque UTF-8 ID, 1–256 bytes). Submit
responses require `remote_ref` plus `receipt_ref` for confirmed outcomes including
`running`; uncertain responses may omit them. A running acknowledgement suspends the
workflow for explicit recovery. Timeouts and local cancellation cannot prove remote
work stopped, including read-only operations. No automatic polling/resubmission occurs.

Verified references are private metadata persisted with settlement. Inspection and
cancellation receive the unchanged original envelope and `loom_remote_ref` in trusted
options, when available. Missing acknowledgements are resolved by original identity;
a mismatched returned reference is rejected. Attempt projections expose only
`submission`: `dispatch`, `status`, `outcome`, `handle_available`,
`observed_at_unix_ms`. Raw references/receipts are never projected. See the
[remote submission contract](remote-submission.md) for exact semantics and fixture
qualification limits. Local worker slots do not measure remote capacity or usage.

### Outstanding operation reservations

Optional instance `capacity.max_outstanding` (integer 0..1,000,000, default
`infinity`) limits admitted queued and unresolved dispatched attempts separately
from local `max_workers`. The admission transaction counts persisted attempts and
records either its reservation or `operation_capacity_denied`. Denial fails the
step without invoking its adapter or retrying automatically. Terminal settlement
releases capacity; uncertain and retry-safe evidence retain it. An undispatched
queue can release on cancellation/restart. Older attempts count when enabling a
limit. There is no restart-time capacity reset or separate release decrement.

Attempt projections expose `capacity.status` (`held`, `released`, `denied`),
`reason` and `limit_at_admission` (integer or null). They expose no cross-scope
occupancy. Startup configuration seeds the durable ceiling; authorized runtime
commands change new admissions. The projected limit describes historical admission. See the [capacity contract](operation-capacity.md)
for atomicity, queued recovery and the current scan-based implementation. This
is operation count accounting, not durable money/token budget settlement.

### Optional durable microunit budgets

An instance may set `budget_microunits`; its operations then require an explicit
`reserve_microunits` and admission enforces both instance and workflow
`limits.max_cost_microunits` ceilings. The optional operation `budget` object carries
`reserved_microunits`. The optional result `usage_microunits` is a nonnegative bounded
integer. A terminal result, receipt and separate `settle_usage` host verification are
required before replacing the reservation with its actual total usage. Unknown usage
stays reserved; overruns count in full. Zero is never inferred from missing evidence.

Attempt `budget` projections expose accounting states and known microunit amounts,
never private receipts. `reconcile` also accepts terminal attempts with pending usage:
these checks preserve accepted work/gate evidence and record only usage/check metadata.
See [operation budgets](operation-budgets.md) for exact admission, authority, legacy
history, restart and qualification boundaries.

### Optional host Mnesia boundary

`loom_effects_mnesia` / `Loom.Effects` offers `open/2`, `accept/2`, `complete/3`,
`cancel/2` and `inspect/2` for a dedicated host-owned local `disc_copies` table.
It is separate from engine workflow storage and authorization. Acceptance binds
the entire original envelope; completion runs transactional host Mnesia writes
and stores the correlated receipt in one transaction. Cancellation fences the
same write boundary. First terminal result wins; replay never repeats a mutation.
Results synchronize the local log, nested transactions fail, and missing evidence
is an error. Receipt retention is bounded by rejecting new admissions at capacity,
never by evicting old receipts/fences. The callback cannot perform nontransactional
external effects. See [host effect boundary](host-effect-boundary.md) for the exact
schema, callback, deadline, capacity, durability and qualification limits.

### Explicit retry

`retry` takes the same exact-target fields as `reconcile` but has its own command
digest and host authority. Only verified `safely_retryable` evidence qualifies.
The new operation envelope optionally includes `retry_of` with original attempt,
operation ID, generation and private receipt reference. Public attempt projections
show `retry` provenance; the old attempt becomes `superseded`. Budget charges and
unknown usage are retained, and a new admission acquires a separate reservation.
See [explicit retry](explicit-retry.md) for lifecycle, authority and restart bounds.

### Bounded repair progress

Operation steps may declare `repair: %{group_id, evidence_step, max_repairs,
max_no_progress}`. The evidence step is a direct operation dependency; each group
forms a serial chain with consistent limits. Completed source results may include
`progress: %{candidate_digest, progress_digest, decision}` (`repair` or `satisfied`)
and require a receipt verified by current `repair` host authorization. Admission
compares persisted fingerprints/counts atomically. Dispatched envelopes may include
a private repair proof. Step/attempt projections expose bounded decisions/counts and
fingerprints, never receipts. See [repair progress](repair-progress.md) for exact
authority resources, satisfied-output passthrough and recovery semantics.

### Delayed verified retry

`schedule_retry` extends the exact-target retry fields with `not_before_unix_ms`.
It requires both schedule and retry authority, records a pending schedule while the
run stays suspended, and rechecks all current eligibility at the due time. One pending
schedule and 32 lifetime accepted schedules per workflow are allowed. `cancel_retry`
binds `workflow_id`, `expected_revision` and `schedule_command_id` plus the normal
version/command ID fields, and cancels only a pending schedule with separate authority.
The public continuation projection includes `retry_schedule` timing/state/reason.
Pending requests survive restart; consumed/interrupted requests never replay dispatch.
See [delayed retry](delayed-retry.md) for timing, cancellation and recovery semantics.

### Runtime local worker controls

[Runtime capacity](runtime-capacity.md) defines instance-wide `manage_capacity`
authority, exact revision/reason commands, persistent pause/drain/resume, immutable
receipts and downgrade fencing (current store schema 9). `observe_capacity` reads current limits
and creator-bound receipts. Workflow admission, durable outstanding reservations,
remote executor limits and budgets remain separate. Boot worker limits seed only
the initial persisted setting; subsequent changes require commands. Dashboard edit
controls are implemented. Separate [outstanding-operation controls](runtime-outstanding-capacity.md)
require `manage_outstanding_capacity`, bind independent revisions and persist the
admission ceiling. Schedulers read it under the reservation transaction; boot
defaults do not overwrite it. Its independently opted-in dashboard editor supports
finite/closed/unlimited previews and passive receipt links. [Runtime budget controls](runtime-budget.md) now require separate `manage_budget`
and `observe_budget` authority, bind exact revisions/reasons and persist enabled or
disabled accounting admission settings without resetting spend. Their independently
opted-in dashboard editor implements finite/zero/disabled previews, required reasons,
fresh authority and passive historical receipts. Disabled hides the amount field.

### Recurring workflow admission

[Recurring schedules](recurring-schedules.md) persist fixed UTC intervals, immutable
workflow templates and skip/coalesce misfire policy. Separate management, trigger,
automatic execution and observation permissions supplement normal workflow authority.
The local recovery owner commits an occurrence and advances its cursor before
submission. Deterministic workflow identity closes the crash window between creation
and occurrence acknowledgement without replaying effects. Pause/resume, explicit
manual triggers and paged history/receipts are implemented in the native API and SDK.
The dashboard editor is the next slice; calendar/cron scheduling is separate.

### Current execution limits

This slice supports fixed DAGs and explicit continuation of never-dispatched work
after verified completion; [workflow continuation](workflow-continuation.md) defines
the command, persisted admission limits and restart behavior. Graph/input/
result limits, registered operations, capacity denial and an overall persisted
wall-clock deadline are enforced. Failure/rejection stops dependent admission and
cancels outstanding local work. Returned unresolved outcomes or worker loss suspend
the run without automatic retries. Instance/project restart suspends interrupted
runs and marks unfinished tasks/executions uncertain; it never replays an operation.
Terminal workflows remain queryable from storage without reconstructing a tree.

Graph admission commits all initial tasks with the submission digest and event.
Step transitions commit task state, workflow projection/revision and event together;
dispatch and completion include the attempt intent/result in that same transaction.
Gate decisions include task state, the exact decision audit and command receipt.
Cancellation requests commit their receipt with the stopping state before notifying
workers. Restart suspension commits affected tasks/executions and its event together.
The coordinator derives aggregate completion from persisted step statuses, and stale
revision races reject the command without crashing its owner. Local SIGKILL recovery
also remains qualified for the suspend-without-replay profile (ADR 0006). Opt-in remote submission, host effect cancellation/fencing and operation budgets
are documented above. Dynamic repair planning, graph expansion, a public question
API and completed-run retention remain future work. Operation declarations are trusted host code, not a sandbox enforcing
read-only behavior. Customer execution qualification remains blocked on slices 06–10.
The root Rebar umbrella builds only the generic Erlang library. The independent Mix
consumer follows `loom_elixir → loom_core → loom_store` and packages Mnesia in load
mode. Its local path and pinned Git builds and release are now qualified.


### Operator audit events (2026-09-17)

Accepted `workflow_gate_decided` events include `actor_id`, `command_id`,
`expected_revision`, `gate_id`, `candidate_digest`, `evidence_digest`,
`policy_version`, `receipt_ref` and `decision` in their JSON data. An operator's
`workflow_stopping` event includes actor, command, reviewed revision and the exact
submitted cancellation reason. Engine-triggered stopping events retain their
engine reason and do not invent a user actor. Trusted context supplies actor ID;
authority references are not projected. Replaying an accepted command does not
append a second action event. Audit events commit with the corresponding state and
command receipt under the documented transactional durability profile.

Current store schema 9 additionally fences older readers/writers that ignore
[host attempt-report revisions](attempt-reports.md). Existing logical records and
index versions are preserved; stop older writers before upgrading.

### Admission hold policy

An immutable definition with `admission_policy => suspend` records capacity/budget
admission denial as a durable hold before dispatch, then suspends under the existing
quiescence rules. Omitted or `fail` preserves terminal denial. Snapshot
`admission_hold` reports policy, exact holds, current admission reasons, and guarded
cancellation eligibility. `loom_query:attention/3` includes the two hold kinds;
ordinary worker queueing and historical terminal denials are not unresolved holds.
Changing limits never auto-resumes work. Existing revision-bound `resume` and
`cancel` commands resolve holds, with fresh admission, compatible registrations,
original limits and current authority; unresolved parallel effects cannot be hidden
by cancellation. See the [complete lifecycle contract](dashboard-attention-inbox.md).

### Bounded accounting contributors and settlement evidence

`workflow_aggregate` and workflow `measurements` accept optional
`include_contributors`, `contributor_limit` (1–100, default 25) and
`contributor_cursor`. Contributor entries carry exact workflow/step/attempt identity
and the accounting projection or retained measurement report used by that total.
Existing scan bounds still apply; no partial aggregate is presented as complete.

The cursor binds the coherent contributor snapshot, query, instance and caller.
Authorization is rechecked for each read; a cursor grants no access. Changed data,
filters or authority yield `contributors.status = snapshot_changed` without stale
entries, alongside the current aggregate. Restart preserves cursor validity when
the underlying evidence and binding are unchanged. A creation-cohort revision
change during selection yields `usage.status = cohort_changed`.

Exact-attempt reads expose `usage_history`: original/effective usage, the original
receipt-reference SHA-256 fingerprint and up to 32 durable corrections with actor,
command, timestamp, previous/replacement usage and receipt-reference fingerprint.
Unavailable legacy metadata is null. Private receipt references, authority and
free-form correction reasons are not public evidence. Fingerprints are identifiers,
not receipt bodies or proof of provider billing. The optional dashboard host
`usage_receipt_links/2` callback supplies separately authorized document links under
the existing artifact validation and delivery contract.

### Host-declared sessions

Optional submission `session: #{namespace => ID, id => ID}` records immutable
conversation/request membership in the exact instance and native scope. In addition
to `submit`, `correlate_session` authorizes the full command on every submission and
replay. The host derives and verifies membership. It grants no execution/read
authority, is not inherited by children/schedules, and cannot be changed on replay.

`loom_query:sessions/3` (`Loom.sessions/3`) lists session summaries; optional `session`
selects chronological member summaries. Current `list` and per-run `read` checks
precede counts and paging. Default page size is 20 (1–100); default/max scope scan
is 10,000. Exceeding the scan or 1 MiB output bounds fails closed. Cursors bind caller,
scope, instance, selection and retained evidence; changed visibility/revisions
return `stale_cursor`. No readable member yields `not_found` on detail. No amounts
or durations are summed. Public workflow summaries add `session` (or `null`).
See [UX-08](dashboard-sessions.md) for freshness, compatibility and UI semantics.
