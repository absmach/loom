# Durable host sender outbox

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

D3 adds the opt-in native `loom_outbox_mnesia` helper and public `Loom.Outbox` SDK.
It persists sender intent and bounded dispatch claims for the
[qualified Mnesia receiver](remote-effect-boundary.md). The host owns transport,
authentication, current authorization and dispatcher supervision. No engine worker,
polling loop, workflow transition or dashboard action is added by opening an outbox.

## API and persisted identity

The host starts Mnesia and chooses a dedicated local `disc_copies` table. `open/2`
creates or checks a set with record name `loom_host_delivery`, attributes `key,value`
and version-1 metadata. Configuration must match on reopen. Existing RAM-only,
incompatible or future-schema tables fail closed.

| API | Behavior |
| --- | --- |
| `open(table, options \\ %{})` | Return a handle for a bounded durable sender ledger |
| `enqueue(handle, envelope, destination)` | Persist the exact original operation and receiver alias; identical replay returns its current snapshot |
| `request_cancel(handle, envelope)` | Persist receiver-fence intent; invalidate an outstanding delivery acknowledgement |
| `inspect(handle, envelope)` | Read the local sender snapshot; never contact the receiver |
| `pending(handle, limit \\ 100)` | Return up to 100 due, unclaimed or expired-claim entries with remaining attempts |
| `dispatch(handle, envelope, callbacks)` | Claim one dispatch durably, invoke bounded host callbacks, then save verified evidence |

All functions return `{:ok, value}` or `{:error, atom}`. Snapshots are private host
data, including the original envelope, destination, intent, state, attempt counts,
next-attempt time, claim expiry, result and sanitized last error. They are not public
dashboard projections or operation-result envelopes. A queued snapshot is not a
remote receipt and cannot certify remote acceptance.

Only `idempotent_mutation` envelopes are supported. The receiver must actually
deduplicate and fence those effects; merely assigning that effect class is not
sufficient. The complete operation envelope is validated, its input digest recomputed,
and its uncompressed Erlang term encoding bounded to 64 KiB. The key is original
instance, complete scope and operation ID. Any changed envelope binding, including
generation, deadline, version or input, conflicts. Destination changes also conflict.

A destination is a 1–256-byte UTF-8 host alias, not a URL or credential supplied by
a browser. The host must keep the alias pinned to the same receiver identity and
deduplication ledger throughout the operation's lifetime. Repointing an alias to a
fresh receiver can duplicate effects and is not a supported migration procedure.
Callbacks, credentials and temporary process identifiers are never persisted.

## Dispatch, authority and evidence

`dispatch/3` requires a map with exactly three trusted host callbacks:

| Callback | Required return |
| --- | --- |
| `authorize(action, destination, envelope)` | `:ok` for current authority; anything else denies |
| `deliver(action, destination, envelope)` | `{:ok, receiver_result}` for a response |
| `verify(action, destination, envelope, result)` | `true` only for authentic evidence from that receiver |

The action is `deliver`, `inspect` or `fence`. Delivery/inspection and cancellation
have separate attempt counters. Each claim increments its counter and saves an
opaque claim token before transport. Failed authorization, callback failure and
interrupted calls consume their claims too. No restart or repeated enqueue resets
these bounds. Concurrent dispatch for an unexpired claim returns `busy`.

Callbacks execute outside Mnesia transactions. Authority is checked before transport
and again after verification. Immediately before transport, the helper also checks
that the claim is still current and that a delivery has not passed its original
deadline. Receiver-side authentication/authorization remains mandatory: a local
check cannot atomically revoke a request already transmitted over a network.
Cleanup authority may allow `fence` even after `deliver` permission was revoked.

An operation with a verified running receipt is inspected on its next dispatch.
After the original deadline, dispatch also uses inspection instead of delivering
work. Cancellation always requests a fence, including after the deadline. A newly
enqueued expired operation is rejected. Repeated enqueue of an existing identity
can still return its saved state after deadline.

Every result must match the original identity, fit its output limit, include a
receipt and have outcome `running`, `completed` or `cancelled`. Schema validation
does not establish authenticity: `verify` must check actual receiver evidence, not
the existence of a string. Verified completed/cancelled results settle the entry;
verified running results leave it uncertain. Missing evidence, malformed results,
denied/revoked authority, exceptions and timeouts retain uncertainty. Earlier verified
running evidence remains an observation, not proof that a worker is currently alive.

Settled entries return their saved snapshot without another callback. These helpers
are trusted host administration, not authorization-bearing external endpoints.
Before passing any saved result to Loom's submit/reconcile/cancel path, host policy
must still verify current authority, evidence and the engine's separate reference
requirements. Outbox progress never automatically resumes a workflow or releases
engine budget/capacity reservations.

## Cancellation and restart races

Requesting cancellation preserves the original identity, changes intent to `fence`
and invalidates the old claim. Repeating that request does not reset fence attempts
or backoff. It does not create a cancelled operation result. A delayed response from
the old delivery returns `stale_delivery` and cannot overwrite the newer intent.
The receiver's mutation/receipt lock decides what actually happened:

- If fencing wins, late delivery/completion returns the cancelled receipt without
  another mutation.
- If completion wins, fencing returns the completed receipt. The sender records
  completion even though cancellation was requested.

The claim lease lasts callback timeout plus 1000 ms. A guardian bounds the entire
authorize/deliver/verify sequence and terminates the local callback worker if its
caller dies. A killed dispatcher/VM leaves durable uncertain state and the consumed
claim. After lease expiry, the host can dispatch the same original operation again
to this qualified deduplicating receiver. This never admits a new Loom attempt.
Local process death or lease expiry does not prove remote execution stopped.

## Bounds and storage boundary

| Option | Default | Allowed range |
| --- | --- | --- |
| `limit` | 4096 | 1–4096 retained operations |
| `max_attempts` | 8 | 1–32 per delivery/inspection series and separately per fence series |
| `retry_delay_ms` | 1000 | 0–60000 between finished claims |
| `timeout_ms` | 5000 | 1–5000 for the whole callback sequence |

Discovery scans the bounded table, keeps at most the requested number of entries,
and orders by due time then identity. A claim whose owner dies becomes available
after lease expiry; it already consumed an attempt. Exhaustion leaves the row
inspectable but excludes it from `pending`. Cancellation retains its separate
allowance even when delivery attempts are exhausted. There is no attempt-reset,
receipt-pruning or automatic guarantee of eventual delivery.

All successful transactions synchronize the local log. A post-commit sync failure
returns `durability_unknown`; inspect rather than infer that nothing was saved.
Nested transactions are rejected. Enqueue is a durable sender operation, not an
atomic transaction with an unrelated host business mutation. Hosts needing that
broader transactional outbox must design its storage boundary separately. Use
trustworthy system clocks; time jumps can alter backoff/lease timing, which is why
receiver deduplication remains necessary even with claims.

Deleting rows or restoring an old sender/receiver backup can lose fences or replenish
attempt limits. Such recovery requires host reconciliation; cluster failover, power
loss, arbitrary external side effects and production network security are unqualified.

## Qualification

`rebar3 eunit --module=loom_outbox_mnesia_tests,loom_outbox_remote_tests` covers immutable
bindings/destinations, scoped reads, capacity races, bounds, future/corrupt layouts,
nested calls, lost acknowledgements, current/revoked/cleanup authority, rejected
evidence, running inspection, deadlines, backoff, attempt exhaustion, callback timeout,
dispatcher death and both cancellation/completion orderings.

The remote fixture uses an isolated receiver VM and **four sender VM boots** against
separate sender and receiver databases. It abruptly exits after queueing, dies after
remote commit but before recording evidence, recovers the original operation with one
receiver mutation, and reopens again with unchanged limits/receipts. Persisted fence
intent survives and blocks delayed delivery. The SDK test exercises the public facade
through Mnesia reopen. Tests use ephemeral loopback sockets and no paid providers.

The [remote host example](../../../examples/remote_host/README.md) now connects this
helper to public SDK submit/inspect/cancel adapters with pinned receiver identity and
authenticated loopback messages. Its seven-VM qualification preserves one mutation,
sender limits and verified engine capacity/usage across restart. The original native
fixture wire format remains test-only; general production transport is separate work.
