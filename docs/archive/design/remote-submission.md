# Explicit remote submission adapters

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

D3 supports opt-in `submit/2` adapters alongside synchronous `execute/2` operations.
The engine commits the original intent before invoking the host, retains verified
remote work references privately, and supplies them to existing inspection and
cancellation callbacks. The deterministic fixture qualifies this lifecycle; it is
not a network transport or a production remote executor qualification. A separate
[receiver boundary qualification](remote-effect-boundary.md) now tests actual
loopback delivery to a host Mnesia receiver in its own VM.

## Registration and invocation

A registry entry may add `dispatch => submit` (`dispatch: :submit` in Elixir).
Omitting it retains `execute`; unknown dispatch values and extra registry keys fail
validation. Implement the selected callback. Both callbacks are optional in the
behavior so a remote-only module need not implement `execute/2`; an absent selected
callback cannot produce a verified result. Adapter module, protocol version and
selected dispatch mode are pinned in the committed attempt. Recovery rejects
switching modes under that attempt. Older attempts default to synchronous execution.

A remote submit callback receives the unchanged operation envelope and host options,
including the existing activity emitter when enabled. The original scoped operation
ID/generation/input digest must identify the host's operation. A supervised job,
linked to its local worker, invokes the callback for at most five seconds or the
remaining original deadline, whichever is shorter. Instance/worker loss stops that
local job. It does not prove any accepted remote operation stopped.

The existing `execute` permission still applies. Separate `submit_operation`
authority is checked immediately before the callback and before accepting its
response; `submit_complete` receives the original envelope plus `result` and verifies
host evidence. The callback rechecks that the workflow is active before invocation.
Hosts must enforce deadlines, idempotency and fences at their actual remote boundary.

## Results and references

The result schema adds optional `remote_ref`, a UTF-8 opaque ID of 1–256 bytes. For
submit adapters, a confirmed outcome (including `running`) requires both `remote_ref`
and `receipt_ref`, plus valid original correlation and bounded output. `uncertain`
may omit references. Host policy verifies the actual acknowledgement, not just the
presence of strings. References must not be credentials, bearer links or instructions.

A valid running acknowledgement settles the local attempt as uncertain and suspends
the workflow for explicit recovery. A verified immediate terminal result follows the
existing terminal result path. No automatic polling, submission retry, remote cancel
or workflow continuation is introduced. Release of the local worker slot is not a
release or measurement of remote capacity, cost or usage. Optional durable
[outstanding-operation reservations](operation-capacity.md) and
[budget admission](operation-budgets.md) are implemented separately.

Timeout, callback failure, malformed identity/result/reference, and unavailable or
revoked result authority preserve uncertainty. Engine-generated timeout/failure reasons
are recorded without treating them as host evidence. A valid authenticated response
arriving after the workflow deadline cannot advance downstream work; its verified
reference remains available for recovery. Neither restart nor an identical workflow
submission repeats the remote callback. Requests lost before reaching the host can
therefore remain unresolved; no guaranteed-delivery claim is made.

Acknowledged references persist in private attempt metadata, atomically with local
settlement. Recovery gets the original envelope unchanged and adds the saved reference
to trusted options as `loom_remote_ref`. Engine-owned values override that reserved
option; it is absent if no verified reference was saved. The host must then look up
the original operation identity. Browser fields never select the remote reference.

A recovery response may omit a known reference; the engine retains it. Returning a
different reference is rejected. If the submission acknowledgement was lost, verified
inspection or cancellation evidence can establish the reference without resubmitting.
Changing operation generation/settings or remapping a known reference requires an
explicit future compatibility/migration mechanism, not a silent substitution.

## Public evidence

Attempt summaries/evidence add `submission` with `dispatch`, `status`, `outcome`,
`handle_available`, and `observed_at_unix_ms`. Status is `not_applicable`, `unconfirmed`,
`acknowledged` or `recovered`. Missing outcomes/times are null. Actual reference and
receipt values remain private. `outcome` describes the observation when the reference
was confirmed, not an ongoing remote health signal; later inspection evidence is
separate. The dashboard's **Remote submission** panel explains this distinction and
links the operator's decision to the existing **Check outcome** and **Stop external
work** controls. Successful recovery still leaves a suspended workflow paused.

## Fixture and qualification

The dashboard's **Remote draft · Submitted work** sample registers `fixture.remote`
as an `idempotent_mutation` with `dispatch: :submit`. A host-owned task simulates
asynchronous work and commits its draft through the existing durable Mnesia effect
helper. The host retains the exact admission receipt in a separate durable table so
that policy can verify an earlier running acknowledgement even after completion.
Final result policy compares the current host receipt. A `remote_lost` fixture drops
the initial acknowledgement and resolves it by original identity during inspection.

This fixture does not make network or paid provider calls, and its task does not
survive a whole host VM shutdown. Persisted evidence does survive. Production systems
must supply their own executor, authenticated transport, remote idempotency, fences
and cleanup evidence; the local Mnesia fence only protects its own transactional
mutation. An opt-in [durable sender outbox](durable-outbox.md) now persists bounded
delivery/fence claims against the qualified receiver. It is a host helper, not
automatic engine resubmission or a verified acknowledgement merely from queueing.

Native/SDK tests cover correlation and receipt rejection, separate/revoked authority,
private reference projections, duplicate admission, missing/changed references,
compatibility pins, submission timeout and shutdown. A blocked read-only remote
submission also remains uncertain after local cancellation. Mnesia restart preserves
acknowledged references and never repeats in-flight submission. Host tests cover
asynchronous completion, lost acknowledgements, forged acknowledgement receipts and
UI reload. The two-VM host qualification now exercises synchronous lost responses,
acknowledged remote submissions and lost remote acknowledgements across abrupt exit,
recovering through the public SDK while retaining one suspended attempt. Chromium
covers keyboard inspection and the submission panel at mobile size and after reload.

Optional [outstanding-operation capacity](operation-capacity.md) now bounds queued
and unresolved remote attempts independently of local submission worker slots.
Unknown results retain reservations through restart; terminal reconciliation frees
them atomically. Currency budgets have a separate opt-in contract; remote executor
scheduling remains host-owned.

## Authenticated durable host integration

The separate [remote host example](../../../examples/remote_host/README.md) registers
a submit-only adapter backed by the durable sender outbox and Mnesia receiver. Queue
admission returns uncertainty, not an invented acknowledgement. A host-supervised
dispatcher supplies current authority and verifies authenticated receiver receipts.
Its inspect callback is strictly read-only; cancellation persists fence intent before
dispatch. Native result policy independently checks receiver evidence and current
authority, including usage settlement. Remote references bind the original identity
to a pinned receiver incarnation and remain private to the normal native lifecycle.

Five sender and two receiver VM boots qualify a lost reply, receiver restart,
duplicate delivery, durable cancellation, recovered references, capacity/usage
settlement and explicit continuation with one attempt. The transport is bounded,
authenticated loopback with a runtime shared key; encryption, general network
deployment and real external executor cleanup are outside its qualified profile.
