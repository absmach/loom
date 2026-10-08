# Outcome inspection and external cancellation

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

D3 now supports explicit inspection of an uncertain attempt in a suspended run.
Inspection does not resubmit, cancel, retry or resume the operation. A separate
explicit cancellation command can ask the host to stop the original effect. Opt-in
[remote submission adapters](remote-submission.md) now retain verified references
and resolve lost acknowledgements by original identity. External fence/inbox/outbox
delivery and persisted retry/budget
admission remain later D3 work. An opt-in [host Mnesia effect boundary](host-effect-boundary.md)
now provides durable receipts and fences for local host mutations.

## Request and authority

`loom_control:reconcile/3` / `Loom.reconcile/3` takes a strict version-1 command:
`command_id`, `workflow_id`, `expected_revision`, logical `step_id`, and `attempt_id`.
The caller cannot supply an outcome, result, receipt, generation or new input.
`Loom.Workflow.reconciliation/4` builds the command from a reviewed snapshot.

Native scope lookup and the separate host `reconcile` permission precede admission.
Authorization receives `#{workflow_id => Id, command => Command}` and is checked
again immediately before inspection and when accepting its result. The additional
`reconcile_complete` permission receives the original envelope with `result` added;
it must verify the observation and receipt against the host's own evidence.
Read permission alone does not grant either action. Host callbacks must return
promptly and must not call synchronously into the reconciliation service.

The accepted command receipt, pending check and request audit event commit together.
Identical replay returns the original receipt without inspecting again; conflicting
reuse fails. An acknowledgement accepts the check request, not the external outcome.
Changed revisions and concurrent checks for the same attempt are rejected.

## Host inspection contract

Operations can implement optional `inspect(OriginalEnvelope, Options)`. It must only
look up existing work/evidence, never call `execute`, resubmit, retry or cancel work.
The stored operation ID/generation/input digest identifies the original effect even
if its response was lost. Callback results use the existing correlated result schema
and output bound. Final outcomes and `safely_retryable` additionally require a receipt
reference, including failed/cancelled read-only operations. A string alone proves
nothing: the host's `reconcile_complete` policy verifies what actually happened.

Attempts pin the adapter module and protocol version at dispatch. Inspection checks
the registered operation/version and effect class against the persisted intent.
Older attempts without this pin are unsupported. Changing the module/effect rejects
inspection; hosts must version semantic changes to code and options themselves.
This check does not fingerprint code or authorize arbitrary upgrade migrations.

## Outcomes and lifecycle

| Observation | Persisted result |
| --- | --- |
| `completed`, `failed`, `cancelled` with verified receipt | Attempt and task settle atomically with output and audit event |
| `running`, `uncertain` | Observation recorded; task/attempt remain uncertain |
| `safely_retryable` with verified receipt | Evidence retained; no new attempt or capacity admission |
| Invalid identity/output/receipt, callback failure, denied authority | Failed check recorded; attempt remains uncertain |
| Five-second timeout | Local inspection job killed; external effect remains unknown |
| Instance/service restart during check | Check marked interrupted; never automatically repeated |

The workflow remains suspended in every case. No task readiness/admission messages
are emitted by reconciliation. Existing deadlines, cancellation intent and earlier
attempt timestamps remain intact. The check timestamp records when evidence was
observed, not an invented external completion time. Receipt contents, adapter
configuration and raw exceptions are excluded from public attempt projections.

Jobs run under the instance's supervisor, outside workflow owners and transactions.
At most eight run concurrently per instance, each for at most five seconds. A
durable ceiling of 32 recovery actions per attempt bounds explicit repeated requests. Requests
rejected for capacity do not consume a check or command ID. Losing a requesting
browser does not cancel an accepted job. Losing the instance stops it; the original
command still replays its receipt after restart and a new ID is needed for a new check.
Results from removed jobs are ignored, and persistence also compares the active
check's command ID. This fences inspection callbacks, not external mutations.

## Dashboard and fixture

Hosts opt into `:reconcile` in `actions/2` and return `:ok` from
`authorize_action(:reconcile, access, command)`. **Check outcome** binds confirmation
to the selected attempt and reviewed revision. It uses the SDK and native policy;
prepared retries retain the exact command ID. The outcome panel shows progress,
errors, last observed outcome and check time, including after reconnect.

The example host's **Recovered draft · Outcome check** fixture records its output
and receipt in one host Mnesia transaction, then simulates a lost response. Inspection
looks up that durable receipt and host policy compares the exact result, including
after an abrupt host restart. The opt-in helper retains up to 4096 operations in this
fixture and refuses new operations at capacity; it never evicts fences. Missing
older Agent evidence stays unknown. See the [host effect boundary](host-effect-boundary.md)
for atomicity and retention limits. Loom does not provide exactly-once external effects.

Native tests cover both storage profiles, replay/conflicts, wrong scope/attempt,
stale revisions/generations, forged/missing receipts, bounds, revocation, duplicate
job results, capacity/attempt limits, timeouts, adapter incompatibility and restart.
SDK, LiveView and Chromium checks cover the authorized UI flow without resuming work.

## Explicit external cancellation

`loom_control:cancel_effect/3` / `Loom.cancel_effect/3` uses the same strict fields as
`reconcile`, with a distinct command digest and permissions. Build it with
`Loom.Workflow.effect_cancellation/4`. It applies only to an uncertain attempt in a
suspended workflow, at the reviewed revision. It does not change `cancel/3`, which
stops workflow admission and may leave external work uncertain.

The adapter must have advertised `cancel/3` at original dispatch, remain compatible,
and still export it. Old attempts lacking this capability remain unsupported.
Separate `cancel_effect` authorization runs at admission, before dispatch and before
accepting a response. `cancel_effect_complete` receives the original envelope plus
`result` and must verify host evidence. Inspection permission does not grant cancellation.

Admission atomically persists the command receipt, a pending recovery job, audit
actor/attempt/revision, and cancellation intent (command ID/request timestamp).
`cancel(OriginalEnvelope, #{command_id => CommandId}, Options)` receives the original
operation/attempt/generation/input binding and the recorded request ID. It must stop
or fence that operation, never start replacement work. It may return a verified
`completed` result when completion won the race, or `cancelled` when the host can
prove future effect acceptance is prevented. Merely sending a stop signal, killing
a local worker, or receiving a cancellation acknowledgement is insufficient.

The same correlated, bounded result schema applies. Final and safely-retryable
outcomes need a host-verified receipt. `running`, `uncertain` and `safely_retryable`
leave the attempt uncertain. Accepted final evidence settles the attempt and task;
the workflow stays suspended in every case. Cancellation intent remains recorded
when later inspection replaces the most recent observation. It does not imply
external resources were cleaned up; no independent cleanup evidence is tracked here.

There is at most one accepted cancellation command per attempt. Identical command
replay returns the original receipt without invoking the callback again. A new ID
cannot send a second cancellation, including after timeout, rejection of evidence,
permission revocation, job-start failure or restart. The durable request may therefore
be recorded without reaching the host. Use explicit inspection to resolve uncertainty;
if the adapter cannot inspect or the host lost evidence, the outcome remains unknown.
This favors no automatic repeated external mutations over guaranteed delivery.

Cancellation shares the eight-job instance limit, five-second deadline and durable
32-recovery-action ceiling with inspection. Checks and cancellation are serialized
per attempt. The existing public `checks` counter now counts both actions. Callback
fences prevent stale job results from being accepted; the host owns the external
fence and its atomic ordering with completion. No engine-only exactly-once guarantee
or production remote executor qualification is claimed.

Attempt `reconciliation` adds `action` (`reconcile` or `cancel_effect`),
`cancellation_supported`, and `cancellation_requested_at_unix_ms` (`null` until a
request commits). Hosts offer `:cancel_effect` and return `:ok` from the corresponding
`authorize_action/3` callback to enable **Stop external work**. Confirmation binds
the exact attempt/revision. The evidence panel retains the request time and last
observed outcome across reloads. It never offers another cancellation for that attempt.

The **External draft · Stop work** demo registers a simulated running effect in its
bounded host Mnesia ledger. Completion writes a draft and its receipt atomically;
cancellation takes the same lock and prevents that write. Tests verify both orderings,
concurrent settlement, duplicate cancellation, wrong generations, missing receipts
and restart. This qualifies the local host mutation boundary only: real remote
products must implement the external fence, effect and receipt in their own system.
Remote execution/delivery and resource cleanup are not provided by this fixture.
