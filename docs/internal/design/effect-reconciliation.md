# Outcome inspection checkpoint

D3 now supports explicit inspection of an uncertain attempt in a suspended run.
It does not resubmit, cancel, retry or resume the operation. Remote submission,
effect fencing/cancellation, host inbox/outbox helpers and persisted retry/budget
admission remain later D3 work.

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
durable ceiling of 32 checks per attempt bounds explicit repeated requests. Requests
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
and receipt in one bounded Agent update, then simulates a lost response. Inspection
looks up that receipt and host policy compares the exact result. This evidence store
is explicitly ephemeral (256 retained receipts); after eviction/restart, missing
evidence remains unknown. Real hosts must commit effects and receipts atomically in
their durable store. Loom does not provide exactly-once external effects.

Native tests cover both storage profiles, replay/conflicts, wrong scope/attempt,
stale revisions/generations, forged/missing receipts, bounds, revocation, duplicate
job results, capacity/attempt limits, timeouts, adapter incompatibility and restart.
SDK, LiveView and Chromium checks cover the authorized UI flow without resuming work.
