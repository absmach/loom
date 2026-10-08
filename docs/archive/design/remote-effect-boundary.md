# Remote receiver receipts and pre-acceptance fences

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

D3 qualifies one remote effect boundary: a host-owned receiver with a local durable
Mnesia database. Its accepted-operation ledger, mutation and receipt use
[`Loom.Effects`](host-effect-boundary.md). The receiver runs in a separate VM from
the sender. This is a receiver contract and conformance fixture, not a production
transport, durable delivery scheduler or guarantee for arbitrary external effects.

## Receiver contract

The host authenticates the peer and authorizes the full original operation envelope
before calling the helper. An operation is keyed by instance, complete scope and
operation ID; all envelope fields are bound by the existing canonical digest.
Neither a receipt string nor a caller-supplied operation ID establishes authority.
Current host policy still verifies evidence before Loom accepts any recovered result.

| Receiver action | Durable meaning |
| --- | --- |
| `accept(handle, envelope)` | Accepted locally; does not prove a worker is currently alive |
| `complete(handle, envelope, function)` | Transactional receiver mutation and receipt committed together |
| `inspect(handle, envelope)` | Exact saved observation; absence is not cancellation |
| `cancel(handle, envelope)` | Cancel an existing pending record; missing identity returns `not_found` |
| `fence(handle, envelope)` | Cancel a pending record or create a cancelled tombstone before acceptance |

`fence/2` takes the same write lock as acceptance and completion. If it wins before
acceptance, later delivery returns that cancelled receipt. If it wins while work is
pending, late completion returns it without invoking the mutation callback. If
completion wins, fencing returns the original completed receipt. A fence never
rewrites completed work or proves that a remote process or cleanup has stopped.

Fencing is allowed after the original deadline. It still validates the entire
envelope and recomputes its input digest. A changed generation, attempt, input,
deadline or operation configuration conflicts; there is no implicit generation
advance. `cancel/2` keeps its original missing-record behavior.

A new tombstone consumes one slot in the receiver's bounded ledger. At capacity a
new fence fails with `capacity_exhausted`; this does **not** certify cancellation.
Existing identities remain inspectable and fenceable. Tombstones and receipts are
never evicted. All successful helper calls synchronize the local log before
acknowledging. Storage-loss/old-backup recovery cannot silently discard fences.

## Lost delivery and acknowledgements

A missing request or response is ambiguous to the sender. Inspect the receiver by
the original identity, or explicitly request a fence and verify the saved result.
Do not turn a timeout, missing record or sender death into a cancelled result.
A lost fence acknowledgement also requires inspection or the same idempotent fence.

The fixture repeats delivery only to this qualified deduplicating receiver, using
the exact original envelope. The saved terminal receipt prevents another mutation,
including after receiver restart. Repeating delivery is not admission of a new
Loom attempt. The engine's [submission path](remote-submission.md) still does not
automatically resubmit an uncertain operation.

When a receiver restarts, a durable running receipt means it accepted the operation;
its old worker may be gone. This helper does not recreate that worker. Host recovery
must determine what happened or establish a receiver fence before certifying a safe
new attempt. Arbitrary network/file/process side effects must never be performed
inside `complete/3`'s retryable Mnesia transaction.

## Qualification

Run `rebar3 eunit --module=loom_effects_mnesia_tests,loom_effects_remote_tests`.
The remote test uses ephemeral loopback TCP ports, a private temporary Mnesia
directory, two receiver VM boots and an abruptly halted sender VM. No dashboard
server, provider, credentials or paid LLM calls are involved.

| Failure or race | Verified observation |
| --- | --- |
| Request discarded before acceptance | Inspection is `not_found`; an explicit fence prevents later delivery |
| Completion acknowledgement discarded | Inspection and duplicate delivery return the one completed receipt and one host write |
| Fence acknowledgement discarded | Inspection recovers the tombstone; late delivery cannot write |
| Sender VM dies after acceptance | Receiver worker survives and completes with the original identity |
| Receiver worker finishes after fencing | Worker returns the cancelled receipt and performs no mutation |
| Twenty delivery/fence races | Both callers agree on the terminal winner; zero or one host write |
| Four concurrent duplicate deliveries | One write and one identical completed receipt |
| Receiver abruptly halts and restarts | Receipts/tombstones survive; duplicate delivery and fencing retain them |
| Receiver dies with pending work | Running admission survives without an invented completion; a new fence blocks late completion |
| Changed binding after restart | Receiver rejects execution and fencing under the conflicting binding |

Native local tests additionally cover expired fences, capacity exhaustion, exact
binding validation, nested transactions and preserving already completed results.
The public SDK test reopens a cancelled tombstone and rejects delayed acceptance.

The test wire format is trusted loopback Erlang terms with a 64-KiB packet bound
and three-second request timeout. It is test-only and has no authentication layer.
The opt-in [durable sender outbox](durable-outbox.md) now adds bounded claims,
backoff, cancellation intent and current authority callbacks across sender restart.
The [remote host example](../../../examples/remote_host/README.md) separately qualifies
authenticated loopback transport and public SDK adapter integration. General network
deployment and non-Mnesia executors remain host integration work. Cluster failover, power loss
and remote resource cleanup are outside this qualification.
