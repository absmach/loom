# Durable host Mnesia effect boundary

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

D3 includes an opt-in native `loom_effects_mnesia` helper and public Elixir
`Loom.Effects` facade for host-owned Mnesia mutations. This provides a durable
accepted-operation ledger, receipts and cancellation fences for that specific
storage boundary. The [remote adapter path](remote-submission.md) separately supports
bounded submission and private references. A [remote receiver qualification](remote-effect-boundary.md)
now exercises this boundary in a separate VM, including pre-acceptance fences.
An opt-in [sender outbox](durable-outbox.md) now persists bounded delivery/fence
claims. Production transport and atomic enqueue alongside unrelated host mutations
remain separate work.

## Host integration

The host starts Mnesia, chooses its directory/node identity and supplies a dedicated
atom table name. `Loom.Effects.open(table, limit \\ 4096)` creates or verifies a
local `disc_copies` set with record name `loom_host_effect` and attributes `key,value`.
It never starts/stops Mnesia or reconfigures its schema. Reopen requires the same
persisted limit and version/layout; RAM-only or incompatible tables are rejected.
There is no automatic conversion or deletion of existing data.

| API | Behavior |
| --- | --- |
| `accept(handle, envelope)` | Persist a running receipt before admitting a new host mutation |
| `complete(handle, envelope, zero_arity_function)` | Commit the function's transactional Mnesia writes and completed receipt together |
| `cancel(handle, envelope)` | Fence a still-pending mutation under the same write lock used by completion |
| `fence(handle, envelope)` | Also persist a cancelled tombstone before acceptance, blocking delayed delivery |
| `inspect(handle, envelope)` | Read the exact persisted result; never start or repeat work |

Operations return `{:ok, correlated_result}` or `{:error, code}`. `open` returns
`{:ok, handle}`. Native functions have the same names/arities and use an explicit
integer limit. Results follow the existing operation-result schema and include a
receipt reference. Receipt strings are not authority; host policy compares the
entire result with a freshly inspected record. Native execute/reconcile/cancel
permissions remain separate and are not granted by this helper.

These functions take trusted host envelopes. They are not browser endpoints or a
replacement for scope authorization. The ledger key is the original instance,
full host scope and operation ID. A canonical digest binds the complete operation
envelope: workflow/task/attempt/generation, input, deadline, operation version,
effect and result limit. The input digest is recomputed and checked. Reusing the
key with any different binding fails, including a higher generation. There is no
implicit generation advance, migration or retry authorization.

## Atomic mutation and fence

`complete/3` takes the same record write lock as `cancel/2`. While the record is
running, the supplied function performs the host mutation and returns bounded JSON
output. Both that mutation and the completed receipt commit in one transaction.
The first terminal outcome wins: after completion, cancellation returns the original
completed receipt; after cancellation, completion returns the original cancelled
receipt without calling the function. Duplicate acceptance also returns the stored
result. Missing records return `not_found` for inspection, completion and cancellation;
absence never proves cancellation. `fence/2` explicitly creates a durable cancelled
tombstone when acceptance has not arrived. It shares the same lock and preserves
any completed result. This is a new opt-in API; `cancel/2` retains its behavior.

The function MUST contain only transactional Mnesia writes in this same database
and pure computation. Mnesia may retry it, up to five transaction retries. Network,
filesystem, subprocess and dirty writes cannot be rolled back by this helper and
must not occur inside it. Callback exceptions, malformed/oversized JSON and elapsed
deadlines abort all transactional writes. Deadlines are checked before and after
the function; inspection, cancellation and fencing remain possible after the deadline.
The running/cancelled outputs are `0` so they fit even a one-byte output limit.

A host can atomically write an outbox row in the function, but this checkpoint does
not deliver it or fence the remote consumer. Marking the local transaction completed
means only that its local mutation/outbox row committed. A cancelled receipt proves
future mutations through this helper are prevented, not that an external operation
or its resource cleanup stopped. Products must design those external boundaries
and verify their evidence independently.

All helpers reject calls made inside another Mnesia transaction, preventing a
successful acknowledgement before an outer transaction commits. On success the
helper waits for a synchronous transaction and local log synchronization. A log
sync failure after commit returns `durability_unknown`; inspect before deciding
what happened. Other callback failures are sanitized to `transaction_failed`.

## Bounds, retention and compatibility

The durable limit is 1–1,000,000 operations per table, default 4096. A metadata row
reserves capacity in the same transaction as first acceptance or a new fence, so competing
operations cannot consume the last slot twice. Results obey the original per-operation
output limit; the operation protocol bounds all input/output traversal and encoding.
At capacity new accepts and new fences fail, while existing receipt inspection,
completion, cancellation, fencing and replay remain usable. A failed fence never
proves cancellation. Restart does not replenish capacity.

There is no receipt/fence eviction, pruning or capacity-reset API. Both completed
receipts and cancelled tombstones must outlive any old execution or command that
could reappear. Hosts should configure a suitable bound and plan retention before
filling it. Deleting records, changing the persisted count or restoring an older
backup can resurrect effects; safe storage-loss/restore reconciliation is not
implemented. Physical layout and metadata/row schema are version 1. Future schemas
fail closed. This is single-node local-log qualification, not cluster failover or
power-loss certification.

## Example and qualification

The dashboard host now uses `Loom.Effects` for its recovery fixtures, with a separate
host-owned draft table. Draft output is written in the same transaction as the
receipt. The `fixture.effect` operation is explicitly an `idempotent_mutation`;
ordinary read-only fixtures retain their existing operation identity and behavior.
The receipt service can restart without losing its records. Tests use isolated
temporary Mnesia directories. Old Agent-only evidence is unavailable after restart
and is never reconstructed from workflow assertions or invented receipts.

Native tests cover atomic mutation/receipt writes, both cancellation/completion
orders, twenty concurrent races, callback/output/deadline rollback, bindings, missing
evidence, nested transaction rejection, incompatible tables and concurrent capacity.
Three disposable VMs abruptly halt after acknowledged completion/cancellation and
during another transaction; reopening preserves committed host rows and receipts,
rejects late completion and exposes no partial mutation. SDK and host tests exercise
the public helper, durable reopen and service restart.

`python3 scripts/check_host_effect_recovery.py` runs two disposable dashboard-host
VMs. It records a draft but simulates a lost response, abruptly exits, restarts and
uses the public SDK's authorized outcome inspection to recover the saved output.
The workflow remains suspended with one attempt. No provider, remote executor or
paid LLM call is involved.
