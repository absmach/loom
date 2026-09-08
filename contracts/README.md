# Loom JSON contracts

These are experimental v1 contracts. **The live submit endpoint still accepts only
[plan-admission.v1.schema.json](plan-admission.v1.schema.json).** The expanded contracts have structural
fixtures and executable semantic checks; execution, durable revision commits and authenticated remote
admission are separate implementation work.

| Contract | Purpose |
| --- | --- |
| [Initial admission](plan-admission.v1.schema.json) | Existing CLI and loopback HTTP submission profile |
| [Plan](plan.v1.schema.json) | Initial external task graph, repository context and completion requirements |
| [Task](task.v1.schema.json) | Role, harness/runtime requirements, dependency predicates and named inputs/outputs |
| [PlanDelta](plan-delta.v1.schema.json) | Atomic proposal to add, replace or remove task specifications |
| [Artifact](artifact.v1.schema.json) | Immutable producer identity, content identity and scoped retrieval reference |
| [Execution result](execution-result.v1.schema.json) | Attempt/fence identity, physical result, typed payload, artifacts and usage |
| [Event](event.v1.schema.json) | Distinction between observations and committed, ordered Loom events |
| [Code](code-result.v1.schema.json), [integration](integration-result.v1.schema.json), [review](review-result.v1.schema.json), [test](test-result.v1.schema.json), [generic](generic-result.v1.schema.json) | Role-independent result payloads |

Schemas use JSON Schema Draft 2020-12. Their `https://loom.local/contracts/` IDs identify bundled schemas;
they are resolved offline, not fetched from a network service. Unknown properties are rejected except in
the event payload, whose type-specific contracts will be defined alongside event producers. Version 1
is the only defined version. Initial Plans have revision 1; accepted graph revision is server state.

See [the complete valid plan](../test/fixtures/contracts/plan-valid.json),
[delta](../test/fixtures/contracts/delta-valid.json),
[repair/retest delta](../test/fixtures/contracts/delta-repair-valid.json), and
[fixture manifest](../test/fixtures/contracts/manifest.json). A structurally valid document can still fail
semantic checks, capability feasibility or authorization. A JSON field claiming a tenant/source identity
does not authenticate its sender.

## Validation and support boundary

Run from the repository root:

```sh
python3 scripts/check_contracts.py
rebar3 eunit
```

The Python check requires `jsonschema` version 4 (`python3 -m pip install 'jsonschema>=4.18,<5'` in a
virtual environment if absent). It checks every schema and fixture against the manifest without network
resolution. EUnit uses the same structurally valid fixtures and exercises semantic rejection and pure
revision previews in `loom_contract`.

The future service validation order is: strict JSON decoding (including duplicate keys), schema
validation, semantic checks, authenticated identity/policy/capability checks, then a transactional
state/version comparison and write. `loom_contract` implements the semantic stage only and assumes
schema-validated maps with binary keys. Its success does not authorize or persist anything. The current
admission code retains its separate initial-profile checks and rejects full-contract requests.

## Identity, units and defaults

- `tenant_id` scopes a Job and every result/artifact/event. `context.project_id` identifies reusable
  repository/project context; `job_id` identifies an accepted run. This distinction is defined on the wire;
  the current `#project{}` run record has not yet been migrated.
- Planner task IDs are logical IDs within a Job. Task specification revisions are positive integers;
  each accepted edit increments the affected specification revision independently of graph revision.
  An execution captures its task revision, resolved artifacts and attempt number once at launch.
- `execution_id` identifies one attempt. `fence_token` is a positive ownership generation assigned by
  Loom. `check_result/3` compares tenant, Job, Task, Execution, task revision, attempt and fence against
  an expected execution snapshot. Allocation, durable storage and ownership enforcement remain pending.
- Durations use integer milliseconds (`timeout_ms`, `duration_ms`); timestamps use Unix epoch
  milliseconds (`occurred_at_ms`); sizes use bytes. Costs use `currency` and integer `minor_units`.
  Token counts are integers. Omitted usage/cost means unknown, never zero.
- Runtime, harness and limits are explicit. Capabilities, models and credentials are references that
  deployment policy must resolve. Plans cannot embed executable commands, environment secrets or local
  workspace paths. A harness reference is resolved to its deployment-controlled invocation.
- Omitted dependency `when` means `succeeded`; omitted priority means `normal`, `optional` means false,
  retry policy means one attempt. Omitted policy means deployment defaults. Requested policy never
  weakens deployment requirements. Schemas do not inject these defaults into submitted JSON.

## Dependencies and completion

A dependency is `{ "task_id": "producer", "when": "tests_passed" }`. Each producer may occur only once
in a consumer's dependency list. Cycles, self-dependencies and unknown task IDs are invalid.
`review_accepted` requires a producer declaring `review-result.v1`; `tests_passed` requires `test-result.v1`.
The producer's role name does not determine its result schema or permissions.

| Predicate | Eligible producer result |
| --- | --- |
| `succeeded` (default) | Execution status `succeeded`; reviews must report `accept`, tests must report `passed` |
| `completed` | Execution status `succeeded`, including an adverse review verdict or failed tests |
| `review_accepted` | Successful harness with a review result whose verdict is `accept` |
| `tests_passed` | Successful harness with a test result whose verdict is `passed` |
| `failed` | Execution status `failed` (infrastructure/harness/contract failure, not an adverse semantic verdict) |
| `cancelled` | Confirmed execution status `cancelled` |

`dependency_state/2` returns `waiting` for active/unknown physical status, `eligible` for a matching
terminal result and `unsatisfied` for a nonmatching terminal result. A zero exit code alone is never an
accepted result. A review requesting revision or tests reporting failures can have execution status
`succeeded`: the harness ran successfully, while its semantic verdict requires follow-up.

An input names a producer task and one of its declared outputs; that producer must also be a direct
dependency. Inputs cannot consume outputs through a `failed` or `cancelled` predicate, because those
results publish no artifacts. Input names and output names are unique per task. Artifact availability remains a separate
eligibility condition: the future scheduler must resolve each input to the exact accepted producer
execution and immutable artifact version before launching the consumer.

`completion.required_tasks` must list every active nonoptional task, and cannot include optional,
unknown or superseded tasks. A required task with an unsatisfied terminal prerequisite needs attention;
it must not silently count as completed. An optional unreachable task can be recorded as skipped.
All required tasks must have accepted successful semantic outcomes and required publication approvals
before Job completion; these scheduling/accounting transitions remain to be implemented.

## Revisions and history

A delta carries tenant, Job, expected graph revision, idempotency key and reason. Operations are `add`,
`replace` (a complete new task specification) or `remove`. A task can be targeted only once per delta.
The final graph, references and completion set are validated together; operation order cannot bypass
checks. Additions must use new IDs; replacement/removal must name an existing task.

`preview_delta/3` takes the current plan, delta and a context map with binary keys `tenant_id`, `job_id`,
`revision`, `status`, `task_states`. The state map must include every previously allocated task ID,
including removed-task tombstones, so additions cannot recycle historical identities. It returns a candidate plan and next graph revision without side
effects. The plan envelope retains its initial revision field; the returned `revision` is the proposed
server graph revision. This preview is not a revision commit endpoint.

Only `created`, `blocked` and `ready` task specifications may be replaced or removed. The preview also
rejects changes to a task whose descendants have already started or become historical. Starting/running,
waiting-approval and terminal task specifications are immutable. Unknown task state is rejected.

Replacement work may declare `supersedes` only for existing terminal tasks. Initial plans cannot declare
supersession. Historical tasks remain in the graph, but superseded tasks leave the active completion set.
An active consumer cannot retain dependencies on superseded work: a repair delta must explicitly replace
or invalidate affected downstream work too. Supersession cannot implicitly cancel a running execution.

Job states `completed`, `failed` and `cancelled` are terminal and reject deltas. `created`, `running`,
`paused` and `waiting_attention` permit revision proposals. A paused Job still admits no new executions.

The future transaction must revalidate the expected revision, immutable-task rules and permissions under
its write lock, increment graph/specification revisions, record the idempotency result and append events
atomically. Identical retries return that result; conflicting key reuse or stale revisions reject. Pure
preview tests do not establish durability, concurrency safety or replay behavior across a restart.

## Results, artifacts and events

A successful execution result must carry a typed payload. A failed/cancelled result carries a classified
error and no published artifacts. All declared outputs must be present with matching names/types on
success; undeclared outputs are rejected. Artifact identities/names are unique and producer identity
must match the enclosing result. Test verdict/count consistency is checked in Erlang. Content hashes
and locations are metadata claims until the artifact store verifies and authorizes access.

Artifact retrieval uses a `store_ref` and `object_key`, not embedded credentials or signed URLs. Content
has a SHA-256 digest, byte size and version. Git payloads identify full commit hashes. Retrying an execution
must create new artifacts; a late result cannot replace artifacts accepted for a newer execution.

Observations have no authoritative sequence or graph revision. Committed events must identify `loom`
as source and carry a positive per-Job `sequence` and `graph_revision`. Events have stable IDs plus
correlation and optional causation IDs. Ordering follows committed sequence, not timestamps or broker
arrival order. Identity authentication, deduplication, cursor replay and transactional inbox/outbox
publication belong to the pending durable integration work.
