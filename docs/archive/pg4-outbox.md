# PG-4: PostgreSQL durable outbox

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../README.md) and
> [current status and roadmap](../internal/roadmap.md). Original evidence and limits remain below.

**Status:** PostgreSQL outbox slice implemented and qualified. This
extends the [effect receipt slice](pg4-effects.md). The
[remote](pg4-remote-host.md) and [dashboard](pg4-dashboard-host.md) integrations are
now qualified; the [embedded host/consumers](pg4-embedded-host.md) complete PG-4.
The subsequent [receiver identity slice](pg4-receiver-identity.md) adds schema 8
and extends this runner with identity and upgrade checks.
The live preview remains on its existing store.

## Sender contract

`loom_outbox_pg:open(Pool, Namespace, Options)` and
`Loom.Outbox.open({:postgres, pool, namespace}, options)` use the existing schema-7
outbox tables and due index. Opening never creates a host business table or runs
migrations. Namespaces are stable binaries of 1–256 bytes. Options are persisted
and must match on reopen:

| Option | Default | Bound |
| --- | --- | --- |
| `limit` | 4096 | 1–4096 retained operations |
| `max_attempts` | 8 | 1–32 per delivery/inspection or cancellation series |
| `retry_delay_ms` | 1000 | 0–60000 |
| `timeout_ms` | 5000 | 1–5000 across all callbacks |

The full original envelope (at most 64 KiB in its native representation), scoped
operation identity and destination alias are bound on enqueue. Only qualified
idempotent-mutation receivers are supported. Destination aliases are trusted host
configuration, not browser-selected addresses or credentials. Changing identity
bindings or destination conflicts; enqueue replay returns the retained snapshot.

Claims commit before callbacks run. Each claim consumes a durable attempt and
carries a random token and monotonically increasing epoch. Delivery/inspection and
fencing have separate bounded counters. Claim tokens/epochs remain private; public
snapshots preserve the existing API, including claim expiry. Namespace row locking
serializes short database mutations. Host authorization, transport and evidence
verification run outside those transactions. There is no automatic dispatch loop.

`pending(limit)` returns at most 100 candidates using the due index, ordered by due
time and operation key. The SQL projection excludes settled/exhausted entries and
holds live claims until expiry (callback timeout plus 1000 ms). Returned payloads
are checked against their binding, identity, state, due and lease projections.
No entire ledger is loaded to produce the candidate list. Namespace capacity and
attempt limits survive reopening; settlement never frees retained capacity.

Cancellation records fence intent, clears any current claim and makes its old
acknowledgement stale. It does not prove remote cancellation. An expired or replaced
claim cannot settle an entry. Current authority is checked immediately before
transport and again after receipt verification. Running work and expired delivery
deadlines cause inspection; cancellation continues to use fencing after expiry.
Verified terminal receiver evidence settles the sender. Missing evidence, denied
calls, callback exceptions/timeouts and lost replies retain uncertainty.

A killed dispatcher leaves its committed claim until expiry. Its local callback
worker is terminated, but a transmitted request may still complete. Receiver-side
authorization, deduplication and atomic fencing remain mandatory. A PostgreSQL
COMMIT error returns `durability_unknown`; callbacks never run after an uncertain
claim commit. Inspect the sender before retrying. Even an uncertain final settlement
may already be durable.

The sender and receiver can use independently owned databases. This helper does not
join arbitrary host transactions, guarantee atomic enqueue with application writes,
provide a network protocol, or restore external effects. Object storage is outside
this slice. No new schema version or permanent second durable backend is introduced.

## SDK usage

```elixir
{:ok, outbox} = Loom.Outbox.open({:postgres, sender_pool, "billing-deliveries"}, %{
  max_attempts: 8, retry_delay_ms: 1000, timeout_ms: 5000
})
{:ok, _queued} = Loom.Outbox.enqueue(outbox, envelope, "billing-receiver")

# The host supplies and supervises these trusted callbacks. They must authenticate
# the receiver and verify actual durable evidence, not just the receipt string.
Loom.Outbox.dispatch(outbox, envelope, %{
  authorize: &Host.authorize_delivery/3,
  deliver: &Host.deliver/3,
  verify: &Host.verify_receiver_evidence/4
})
```

Existing Mnesia callers keep their old configuration during this staged transition.
Both backends are not intended to remain supported after PG-8.

## Reproduce

From the repository root, with Docker and the existing dependencies installed:

```sh
ERL_FLAGS='+S 4:4' python3 scripts/check_postgres_outbox.py \
  --output /tmp/loom-pg4-outbox-check
```

Choose a fresh output directory each time. The runner provisions unique disposable
PostgreSQL databases, random credentials and independent sender/receiver pools.
It runs foundation/store regressions, effect receipt checks, SDK tests and outbox
qualification, then deletes its containers and volumes. It never contacts a model
provider or changes the live preview.

Tests cover duplicate enqueue/dispatch, separate-database receiver writes, lost
receiver acknowledgements, cancellation winning before delivery and completion
winning before fencing, stale acknowledgements, current authority and evidence,
capacity/attempt limits, callback timeout, due backoff, expired envelopes, killed
dispatchers, fresh-VM recovery after receiver commit, reopen, corrupt records and bounded due queries with over 100 entries.
A protocol proxy withholds confirmed COMMIT replies for enqueue, claim, settlement
and cancellation intent; evidence must remain inspectable and counters cannot reset.

Durable receiver identity is implemented in the [schema-8 slice](pg4-receiver-identity.md).
The remote and dashboard business-state integrations and the
[embedded host/consumers](pg4-embedded-host.md) are qualified, completing PG-4.
Offline migration remains PG-5; full PostgreSQL release, restore and
performance qualification remains PG-6.

## Qualification record

Passed 2026-09-24: `/tmp/loom-pg4-outbox-2/report.json`, source digest
`9aa25b39dfb3bf7088abf49458353c4b5a71c185e5d0e0b8f881a745e556edd9`.

- Foundation: 4 tests; store: 8; effects: 9; outbox: 12, all passed.
- SDK: 40 tests passed in the effects stage, with the PostgreSQL outbox test
  deliberately skipped until its databases were created; that test then passed
  in the outbox stage (41 distinct SDK tests exercised in total).
- The proxy confirmed and withheld four outbox COMMIT replies, in addition to
  the one store and one effect reply checked by their existing stages.
- Four fresh VMs queued, crashed after receiver commit, recovered and reverified
  the sender. Receiver writes remained one; cancellation, capacity and exhausted
  attempts survived reopening. Tests use separate sender and receiver databases.
- Existing Mnesia outbox/effects, remote crash recovery and API boundary regressions:
  20 tests passed separately on the same source.
- Disposable-container/volume cleanup and unchanged-source checks passed.

The initial run `/tmp/loom-pg4-outbox-1` retained 10 passing outbox cases and one
failed fault-control test: its command used `stats` instead of the proxy's `status`.
The test harness was corrected, the fresh-VM case added and the complete runner
rerun. No production assertion or deadline was weakened.
