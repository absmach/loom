# Core concepts

## Host, instance and scope

The **host** is your Elixir application. It owns authentication, product permissions,
worker implementations, external services and business data. A **Loom instance**
is an engine supervision tree started by that host. Its binary `id` is a persistent
storage namespace; an optional OTP `name` is how local callers find it.

Use stable instance IDs across deploys. Two concurrent instances cannot own the
same durable namespace. Different instances can share a pool/database while keeping
workflow identity separate. A **scope** identifies the application, tenant and
resource within an instance. A trusted host constructs the scope and actor context;
it does not accept a browser's claim to be another tenant or actor.

```elixir
context = %{
  schema_version: 1,
  scope: %{application: "documents", tenant: "acme", resource: "invoices"},
  actor: %{id: "user-42", authority_ref: "grant-reference"}
}
```

`authority_ref` is a reference for your policy to verify against current grants.
It is not an engine-issued permission. The host implements `Loom.Authorization`;
only `:allow` grants access. Queries and operation completion also recheck authority.
A remote worker's claim, start, lease renewal and every journaled call recheck the
run owner's current `execute` authority, so an agent acting for someone stops at
its next call once that person loses access. A call that already began can still
record its result.

## Definition, workflow and command

A **definition** is a versioned, finite directed acyclic graph. Operation steps name
registered operation/version pairs; gate steps require an explicit host decision.
The graph has declared limits on steps, attempts, duration, output and cost.
Submitted data never selects arbitrary BEAM modules or executable paths.

A **workflow** (a **run** in the dashboard) is one execution of a definition with
input, identity, scope and retained history. `host_run_id` connects it to your
product's own request. A **command** requests a change: submission, approval,
cancellation, inspection, retry, continuation or a limit update.

Choose stable command IDs for one logical request and retain the exact payload.
A replay retrieves the original outcome when allowed; it is not an instruction to
do the action again. Reusing an identity with conflicting content is rejected.
Many commands include an `expected_revision` obtained from a current snapshot.
Refresh and review stale state before issuing a new decision.

## Steps and attempts

An operation step becomes eligible when its dependencies permit execution and the
engine admits it under capacity, budget and policy checks. Its **attempt** retains
one concrete invocation, including an operation ID, generation, deadline and input
digest. A retry creates another attempt and retains the earlier evidence.

A **journaled** operation records each model or tool call as a step journal entry.
Later attempts of the step reuse recorded results, and the attempt that makes a call
gets back the same recorded value, not the one its code returned: JSON object keys in
Loom's order, with no `undefined` fields, tuples or native number types left, so
anything computed from it is the same on every attempt. A lost worker whose open
entries are all safe to repeat is replaced automatically. Journaled code can also
sleep or wait for a signal, or start declared child runs and join them: the attempt
ends as `yielded`, frees its worker, and a new attempt resumes after the pause. A
caller's synchronous request is delivered to such a wait, and the step's `respond`
is returned to the caller. See the SDK's
[journal reference](../packages/loom_elixir/README.md#journaled-operations-reuse-work-after-a-lost-worker).

A step can declare an **automatic retry** policy with a maximum attempt count and
exponential backoff. It applies only when a read-only or idempotent operation, or
a billable one the host has opted in, reports a definite `failed` result; the step waits in `retry_waiting` and then
admits a new attempt under the normal limits. Uncertain outcomes never retry
automatically. See the SDK's [automatic retry reference](../packages/loom_elixir/README.md#automatic-retry-with-backoff).

The worker receives `input["workflow"]`, `input["step"]` and
`input["dependencies"]`, keyed by dependency step ID. It returns a correlated
result using `Loom.Operation.result/4`. Outputs are bounded JSON values with string
keys; `:null` represents JSON null. A successful process exit alone is not an
accepted workflow result.

A gate decision binds the exact candidate digest, evidence digest, policy version
and workflow revision. Your host must authenticate its approval receipt and actor.
A nonempty receipt string does not prove approval.

## States and operator decisions

| Run state | Meaning and next action |
| --- | --- |
| `active` | Work can be running or waiting for dependencies/local capacity. Inspect the step and execution panels. |
| `waiting_for_approval` | Review the gate's candidate and evidence, then approve or reject through an authorized host action. |
| `suspended` | Execution stopped with interrupted or uncertain work. Inspect the exact attempt before continuing or retrying. |
| `completed` | Required workflow steps finished under the declared contract. External product acceptance still belongs to the host. |
| `failed` | The workflow could not complete under its limits or accepted operation outcomes. Read the retained reason and attempts. |
| `rejected` | A gate was rejected. |
| `cancelled` | Cancellation completed under the workflow contract. A cancellation request alone does not establish this outcome. |

Native task/attempt states are more detailed than workflow states. For example, a
step can be `sleeping`, `retry_waiting`, or `skipped` because its `run_if` condition
was false; a skipped step counts as settled for its dependents. Use returned
eligibility and continuation evidence instead of guessing permitted actions from
a color or status label.

## Effects and uncertainty

| Effect class | Intended use |
| --- | --- |
| `:read_only` | Work that does not mutate external state or incur a charge. |
| `:billable` | Work that may incur charges, including model calls. |
| `:idempotent_mutation` | A host-controlled mutation with real deduplication and verifiable receipts. |
| `:uncertain_mutation` | A mutation whose outcome may be unknown after interruption. |

Loom durably records an effect intent before invoking the worker. Database state,
events and command receipts commit together. That transaction cannot make an
arbitrary remote API or filesystem write atomic with workflow state.

An interrupted effect can have happened even when its result was not received.
Loom suspends uncertain work and does not automatically replay it. The effect class
is a declaration, not an exactly-once guarantee. Optional `inspect/2` and `cancel/3`
callbacks let the host recover evidence or request a fence; for a remote attempt
no worker reported on, `inspect/2` is asked too. An embedded `:read_only` operation
without `inspect/2` is inspected by Loom itself as safe to retry (receipt
`loom:read-only`): its declared effect says repeating it changes nothing.
Inspection does not resume a
workflow. When nothing can tell, an operator can state the outcome of a suspended
run's uncertain step with `resolve_step`, so no run is left with no way on or out. Retry requires verified retry-safe evidence; continuation after
verified completion preserves the original attempt and limits. A run can end with
an attempt still uncertain (cancelled once its other attempts were settled, or
failed): that attempt can still be inspected, its effect cancelled, or its outcome
resolved, which settles the attempt alone and releases its outstanding-operation
slot. The run and its steps stay as they ended.

`Loom.Effects` can commit a PostgreSQL business mutation and its receipt in the same
transaction. `Loom.Outbox` retains delivery intent for an authenticated, deduplicating
receiver. The host still owns transport, polling, verification and supervision.

## Capacity, budgets and measurements

**Local worker capacity** limits local concurrent execution. Setting it to zero
pauses new local worker starts; active work continues. **Outstanding-operation
capacity** limits unresolved admitted operations, including work that has outlived
a local worker. An uncertain attempt holds its slot until it is settled: by an
inspection's definite outcome, by an inspection that finds it safe to repeat
(whether or not it is then retried), or by an operator's resolution, also after
its run ended. These limits are shared across scopes in an instance and require
separate administrative permissions to change.

**Flow control** is declared on a definition and limits runs per key, a value taken
from the run input: concurrent runs (`max_running`, with `queue`, `cancel_newest` or
`cancel_in_progress`), starts per time window (`rate`) and bursts (`debounce`, which
runs only the last). Runs that must wait are `held` and start in submission
`priority` order. `cancel_in_progress` never ends a suspended run whose effect
is still unknown: it stays suspended for an operator, and the newer run waits. Remote pools separately share worker capacity fairly between
tenants with weights and per-tenant limits.

**Placement** routes remote steps to workers. An operation step's `placement`
names labels a worker must have (`require`) and labels it should have (`prefer`);
workers send their labels, an instance name and a build with discovery, a run's
pending list and claims, and a worker without the required labels neither sees
the attempt nor can claim it (`placement_mismatch`). A definition marked `sticky` keeps each later remote step on
the worker instance that claimed the run's previous one: `hard` waits for that
instance, `soft` lets any matching worker take the step after a short grace period.
[Worker versioning](worker-versioning.md) pins each run to the worker build that
was current when it was submitted, so deployments do not move running runs.

A budget reservation bounds admitted work. Missing settlement evidence means
unknown usage, not zero. Host-verified receipts settle or correct accounting.
Reported model names and token counters are observations; they do not establish
prices, verified charges or the model actually used.

**Streams** are a run's ordered output for applications (progress, partial results,
model tokens), resumable by sequence and kept with the run. **Events** are ordered workflow history. **Activity** is a bounded stream of
redacted observations/logs. **Attempt reports** retain versioned host observations
beyond rolling activity. **Artifacts** are host-owned bytes and authenticated links;
a workflow backup alone cannot recover an external object store.

## Schedules and retention

**Event triggers** subscribe a definition to an event type with optional payload
filters; publishing an event starts one run per matching trigger, deduplicated by
event ID. [Inbound webhooks](webhooks.md) publish signed Stripe, GitHub, Slack and
other provider requests as events.

Recurring timezone schedules, automatic step retries and delayed retries are
different mechanisms. A recurring schedule submits new workflows under current host
authority; a one-off schedule does the same once at an absolute time. An automatic retry follows a step's declared backoff after a definite
failure. A delayed retry is an explicit retry of an eligible attempt after a
not-before time. None of them makes an uncertain effect safe to repeat. See the SDK's [schedule reference](../packages/loom_elixir/README.md).

Optional event windows bound retained event history. Expired cursors require a new
snapshot and subscription; they do not erase command receipts or billing evidence.
A small event window is not full archival, receipt expiry or database compaction.
