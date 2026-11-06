# Extending operations and adapters

Use a host operation for product behavior. Use `Loom.Code.Agent` when extending
the optional Loom Code application. Keep both outside the generic scheduler and store. The old native
`loom_worker_cli`, planner, reviewer and standalone runtime adapter interfaces are
not current extension points.

## Host operation contract

Implement [Loom.Operation](../../packages/loom_elixir/lib/loom/operation.ex) and register
its module under a trusted binary name/version with explicit effect classification:

```elixir
%{{"invoice.issue", "1"} => %{
  module: MyApp.IssueInvoice, options: %{service: MyApp.Billing},
  effect: :idempotent_mutation
}}
```

The version identifies semantics/configuration compatible with retained attempts.
Do not resolve module names from workflow input or convert tenant input into atoms.
The original envelope carries exact execution identity, scope, input digest,
generation and deadline. Its input separates workflow, step and dependency values.
Use `Loom.Operation.result/4` to preserve correlation fields.

| Callback | Responsibility |
| --- | --- |
| `execute/2` | Perform a registered local invocation and return a correlated bounded result. |
| `submit/2` | With `dispatch: :submit`, admit work to a host executor using the original identity; verified running acknowledgements suspend for later inspection. |
| `inspect/2` | Read existing evidence for the original operation; never resubmit, execute or cancel it. |
| `cancel/3` | Request a fence/cancellation of the original operation; report verified actual outcome, which may already be completed. |

Submission/inspection/cancellation callbacks have short engine-enforced bounds;
they are not a place to wait indefinitely for remote work. A lost remote reference
must be recovered by original identity. Do not create replacement work on ambiguity.
See the [SDK reference](../../packages/loom_elixir/README.md) for exact permissions,
response shapes and command limits.

## Authorization and receipts

Implement `Loom.Authorization.authorize/4`. Resolve current grants from host-owned
identity/context and return only `:allow` or `:deny`. A missing callback, exception
or different response denies. Keep callbacks short and avoid reentering the workflow
owner or capacity/recovery owner that is calling them.

Separate execution from completion verification. For effects, completion receives
the original envelope with a result. Verify the receipt against the exact operation,
actor/scope and output. Gate approval binds candidate, evidence, revision and policy.
Reconciliation, retry, report updates, capacity changes and schedule actions have
separate permissions; granting ordinary workflow reads does not grant administration.

Use stable authority across restarts. A development policy matching a fixed receipt
string is a fixture, not a reusable production receipt-verification implementation.

## SQL effects and durable dispatch

Use `Loom.Effects` only when the business mutation and receipt can share a PostgreSQL
transaction. Its completion callback takes one transaction context; execute trusted
parameterized SQL through `Loom.Effects.query/3`. No network calls, processes or
filesystem writes belong inside it. Inspect an ambiguous COMMIT before retrying.

Use `Loom.Outbox` for retained sender intent toward a receiver with exact deduplication
and cancellation fences. Keep receiver identity stable, authenticate transport and
verify receipts under current authority. The host supplies the dispatch loop and
supervision; enqueueing does not prove delivery or update the engine workflow.

The [dashboard host](../../examples/dashboard_host/lib/dashboard_host/postgres_effects.ex)
and [remote host](../../examples/remote_host/README.md) provide concrete examples.

## Airlock execution and accounting

Use `Loom.Airlock.Operation` with trusted command/callback handlers and an independent
stop-evidence verifier. Use `Loom.Airlock.Gateway` for stable-call accounting with a
policy that verifies entitlements, request bounds and provider usage. Optional
`settled/2` and `rejected/1` callbacks acknowledge durable product updates. They must
be idempotent; missing evidence retains uncertainty.

The [internal reference](execution-accounting.md) documents responsibilities, units,
recovery and executable contracts. [Runtime admission](../runtime-admission.md)
describes service/journal wiring. A coding harness can run inside the Airlock
session without implementing Loom Code's optional `Agent` interface.

## Coding agents

Implement `Loom.Code.Agent.execute/3` for `:plan`, `:code` and `:review`; the host
passes a trusted worktree, objective, prior evidence and runtime bounds. Keep plan
and feedback under 1024 bytes, use the documented JSON result contracts and return
bounded sanitized errors. Review may not edit the candidate. Use the supplied
worktree without publishing, pushing, merging or changing Git configuration.

The built-in [CLIAgent](../../packages/loom_code/lib/loom_code/cli_agent.ex) owns provider
invocation/decoding and uses `Loom.Code.Process` for bounded process execution.
`ProviderStream` selects public lifecycle/usage fields; unknown events are ignored.
Do not forward raw transcripts or private reasoning into activity. Custom agents
own redaction, measurement coverage and external request idempotency.

See [Agent adapters](../coding-workflows.md#agent-adapters) for user configuration and
[the coding package](../../packages/loom_code/README.md) for the live/offline evidence boundary.

## Focused extension tests

For a new operation or adapter, cover the success shape, dependency input, denial,
invalid/oversized results, interruption after possible effects and the original
identity used during inspection/replay. An idempotent label alone is not a test of
deduplication. Include a receipt mismatch or changed-authority case where relevant.

Use deterministic fixture services/processes by default. Test process cleanup only
when modifying process ownership, and real PostgreSQL receipt atomicity when changing
that boundary. Ordinary adapter work should not trigger every engine/import/browser
suite. Select the relevant [focused checks](testing.md).

## Historical standalone callbacks

<a id="clarification-and-repair-callbacks"></a>
<a id="objective-assessment-callback"></a>

Older design records link here for standalone planner clarification, dynamic repair
and objective-assessment callbacks. Those callbacks belonged to the removed
standalone application and are not current extension points. The current coding
product uses the finite `Loom.Code.Agent` stages and native operation/gate contracts
above. The old implementation/reference remains in Git history; do not implement
its callback names in a current host expecting the engine to invoke them.
