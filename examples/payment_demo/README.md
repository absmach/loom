# Payment demo: killed mid-charge, charged once, refunded

A checkout charges a card and then ships. This demo kills the worker with
`SIGKILL` right after the payment provider has taken the money, before the worker
can report it, then lets shipping fail. It checks what a payments team cares about:

- the card is charged **exactly once**, although the charge ran twice;
- the charge is **refunded** when the order cannot be completed;
- an order that ships is charged once and never refunded.

```sh
python3 examples/payment_demo/demo.py
```

It needs Elixir and Python 3 and takes about 10 seconds (the first run compiles
`packages/loom_server`). Output:

```
Order 1 (lamp-blue, 49.00 EUR) submitted; worker-a picks it up
worker-a was killed with SIGKILL right after the provider charged the card (exit -9)
worker-b starts; Loom gives the charge to it once worker-a's 3 s lease lapses
Order 1 ended failed: shipping reported out of stock
Compensation run completed: steps ['undo-1-charge']
Charge step attempts: [(1, 'failed'), (2, 'completed')], retry reasons ['worker_lost', None]
Order 2 (mug-white, 15.00 EUR) ended completed

Provider ledger:
           charge ch_1f7df67e63  49.00 EUR  order-1-537519
           charge ch_5a47dd43be  15.00 EUR  order-2-537519
           refund re_398edf8c3f  49.00      of ch_1f7df67e63

ok    the killed worker's charge attempt was recovered as worker_lost
ok    order 1: the charge was requested 2 times, with one idempotency key
ok    order 1: the card was charged 1 time(s)
ok    order 1: the charge was refunded 1 time(s) after shipping failed
ok    order 2: shipped, charged once, never refunded
```

The demo exits non-zero if any expectation fails.

## What runs

| Piece | File | Role |
| --- | --- | --- |
| Loom service | `host.exs` | The `checkout` workflow: step `charge`, then `ship`. |
| Workers | `demo.py` (`charge`, `ship`, `refund`) | Python processes using `loom_worker`. |
| Payment provider | `demo.py` (`Provider`) | Like a real provider: one charge per idempotency key, repeats return the existing charge. It kills the first worker once it has recorded the first charge. |

The charge is a journaled call that registers its refund next to it:

```python
payment = ctx.step("card", "idempotent_mutation",
                   lambda key: call_provider("/charges", body, key),
                   compensate={"operation": "payments.refund", "version": "1", "input": amount})
```

## What happens

1. **worker-a** claims the charge. Loom gives the journaled call an idempotency
   key; the provider charges the card under it, then the worker dies before it
   can tell Loom the result.
2. The worker stops renewing its lease. After 3 s (the operation's `lease_ms`)
   Loom marks the attempt `worker_lost`. The open call is an
   `idempotent_mutation`, so it is safe to repeat: Loom queues attempt 2.
3. **worker-b** runs attempt 2. The call gets **the same idempotency key**, and
   the provider returns the charge it already made. One charge.
4. `ship` fails for good (`out_of_stock`, not retryable), so the run fails.
5. Because the run failed after a call with `compensate` completed, Loom starts
   one compensation run, `checkout.compensation`. Its step `undo-1-charge` calls
   `payments.refund` with the original call's input and output (the charge id),
   and the refund is itself an idempotent journaled call.

The same guarantees hold for workers in any SDK and for embedded Elixir
operations. To reproduce these failures at exact points in your own tests
without killing processes, use the [failure test kit](../../docs/testing-failures.md);
the [saga](../../docs/execution-primitives.md#sagas-undo-completed-work) section
explains compensation.

## On PostgreSQL

The demo uses in-memory storage unless `LOOM_PG_DATABASE` is set. Then the Loom
service uses that database, which must already be migrated (see
[`examples/embedded_host`](../embedded_host/README.md) for migrating a database
with a separate migration role):

```sh
export LOOM_PG_HOST=127.0.0.1 LOOM_PG_PORT=5432 LOOM_PG_DATABASE=loom_payment_demo
export LOOM_PG_USERNAME=loom_runtime LOOM_PG_PASSWORD='<runtime password>'
python3 examples/payment_demo/demo.py
```

## Killing Loom too

On PostgreSQL, `--crash-loom` also kills the Loom service with `SIGKILL`, twice,
and restarts it from its database each time:

```sh
python3 examples/payment_demo/demo.py --crash-loom
```

1. Together with worker-a, right after the provider charged the card.
2. Right after the provider made the refund, before Loom recorded it.

Each time, the restarted service picks the run up where it was. The charge and
the refund each run twice with one idempotency key, so the provider still shows
one charge and one refund:

```
ok    Loom itself was killed 2 times mid-order and restarted
ok    order 1: the refund was requested 2 times, with one idempotency key
```

This mode starts the service with `remote: %{recovery: :reattach}` and a 5 s
lease (`LOOM_REMOTE_RECOVERY` and `LEASE_MS` override them): a restarted service
reattaches to attempts whose lease has not run out, and recovers them like any
lost worker when it does. With the default `recovery: :explicit`, a restart instead
suspends every active run with `restart_requires_reconciliation`, for an operator
to inspect before anything runs again.
