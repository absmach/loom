# Embedded native contracts, version 1

**Status:** Validation implemented; execution and public facade wiring pending.
**Date:** 2026-09-16
**Plan:** [Embedded implementation backlog](embedded-implementation-plan.md)

`loom_protocol` defines pure validators for the first native Erlang/Elixir
boundary. These maps contain no storage records or process references. They are
pre-release contracts: publishing the SDK will establish their compatibility
policy. Current standalone `loom_api` methods retain their existing interfaces.

## Calling convention and trust

The planned facade takes an explicit instance reference, host-built context and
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
| `definition` | `name`, `definition_version`, `policy_version`, `limits`, `steps` |
| `submission` | `command_id`, `host_run_id`, `definition`, `input` |
| `question_answer` | `command_id`, `workflow_id`, `expected_revision`, `question_id`, `question_revision`, `answer` |
| `gate_decision` | `command_id`, `workflow_id`, `expected_revision`, `gate_id`, `candidate_digest`, `evidence_digest`, `policy_version`, `decision` (`approve`/`reject`), `receipt_ref` |
| `cancel` | `command_id`, `workflow_id`, `expected_revision`, `reason` (up to 4096 UTF-8 bytes) |
| `query` | Event-page request: `workflow_id`, `after_sequence`, `limit` (1–500) |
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
acyclic graph. The shared topology code is also used by the standalone planner.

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
Snapshot/list projections, subscription methods and retention cursor errors remain
pending and must be specified before the SDK consumes them.

## Shared deterministic fixture

Source: [`test/fixtures/embedded_workflow.term`](../../../test/fixtures/embedded_workflow.term).
Tests already consult this file directly; Elixir can use `:file.consult/1` without
translating its definition. It contains draft → review → acceptance gate, pinned
operation/policy versions and finite limits. Input confirmation occurs in the
host before submission. No repository, model or paid provider is required.

The executor harness to be added in slice 03 will use these modes:

| Mode | Deterministic behavior / expected observation |
| --- | --- |
| Immediate | Draft returns `draft-v1`; review returns matching evidence; host approval completes |
| Delayed | Draft returns running; an explicit test signal delivers completion; reads/cancel remain responsive |
| Rejected | Host rejects the exact gate occurrence; run becomes rejected |
| Failed | Draft fails; review and gate never execute |
| Cancelled | Cancel during delayed draft; fixture acknowledges cancellation; run settles cancelled |
| Uncertain | Fixture reports uncertain mutation; reconciliation supplies the receipt before advancing; no second mutation |

These modes are a shared specification. Current tests validate the graph and
boundary envelopes; they do not execute this workflow end to end yet.

## Extraction and storage migration

| Current code | Destination / responsibility |
| --- | --- |
| `loom_protocol`, graph topology, scheduler/task lifecycle, capacity, generic context and notifications | Engine; thread explicit dependencies through existing processes |
| `loom_api` | Control / Events and Query facades; preserve standalone delegates during migration |
| `loom_store`, Mnesia backend | Engine-private persistence and atomic transition implementation |
| Git/merge services, Markdown planning, coding review/acceptance rules, shell/CLI adapters | Optional coding profile |
| TUI and standalone CLI startup | Standalone composition root |
| `packages/loom_elixir` | Planned SDK → engine only |
| `packages/loom_dashboard` | Planned UI → SDK + Phoenix/LiveView |
| `examples/dashboard_host` | Planned host → SDK + dashboard |

No engine dependency may point to the dashboard, a product, or the optional coding
runtime. Physical extraction and consumer builds are slice 04 work.

The initial explicit store handle is `loom_store:open(InstanceId)`, with Mnesia
configured by the host. Scoped records use fixed tables, keys containing instance
and logical table, an index on that namespace, and independent instance counters.
No Mnesia table or atom is created per instance. Existing standalone tables retain their
layout; opening another instance neither clears them nor changes backend config.
Incompatible scoped table layouts fail to open. This is logical in-process
isolation, not an authorization boundary against arbitrary host code.

The current scoped store operations are individual Mnesia dirty operations.
They do **not** provide atomic workflow transitions, workflow-scoped event cursors,
command idempotency or effect receipts yet. Host-owned schema lifecycle and orderly
Mnesia restart are tested; replicated failover, abrupt VM/power loss, schema
migration, backups and retention remain qualification work. Future migration must
version schemas explicitly, map existing standalone records into a configured
default scope and validate counts/identities before switching readers. Never
silently reinterpret or erase existing data to make a new layout fit.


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
options remain the existing coding configuration until profile extraction.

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
Other instances continue running. This does not implement durable asynchronous
effect reconciliation or power-loss qualification.

The existing coding MCP bridge carries the issuing context process locator along
with its capability. Requests still validate that capability; a stale locator fails
without falling back to a default instance. This trusted-node transport detail is
separate from the native v1 public maps above.

`dependencies/1`, `service/2` and record-based `start_project/3` are internal
extraction helpers, exercised by `loom_instance_tests`. They are not the planned
public Control API or Elixir SDK. Structured workflow submission, generic gates,
optional coding supervision and the shared draft/review/gate executor fixture are
slice 03; independent package consumption follows in slice 04.
