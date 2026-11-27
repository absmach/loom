# Testing failure handling

The hard bugs in durable workflows live at the moments that are hard to reproduce: the
worker dies right after the payment provider charged the card, a lease expires while
the worker is still running, the network splits for a minute, or a result is lost after
the work happened. Loom's failure test kit makes the engine behave as if exactly that
happened, at exactly that point, so a test can prove what the application does next.

Faults are injected inside the engine, so they work the same for embedded Elixir
operations and for remote workers in every SDK. They are off unless the instance is
started with `fault_injection: true`; the [development server](getting-started.md#local-development-server)
enables them.

## Faults

| Fault | What happens |
| --- | --- |
| `%{kind: :crash, key: "charge", at: :before_call}` | The attempt dies when it asks for journaled call `charge`, before the effect runs. |
| `%{kind: :crash, key: "charge", at: :after_call}` | The effect ran, then the attempt died before its result was recorded: the result is lost. |
| `%{kind: :crash, key: "charge", at: :after_commit}` | The result was recorded, then the attempt died before the worker heard back. |
| `%{kind: :outcome, step: "ship", outcome: :uncertain}` | The attempt's reported outcome is replaced with uncertain, as if its result was lost after the work happened. |
| `%{kind: :outcome, step: "ship", outcome: :failed}` | The attempt fails with a retryable `"reason" => "fault_injected"`. |
| `%{kind: :lose_lease, step: "draft"}` | A remote attempt's lease expires as soon as its worker starts it: the worker runs on as a zombie, its later calls are refused, and the step recovers. |
| `%{kind: :partition, duration_ms: 60_000}` | Every remote worker request fails with `unavailable` for that long on the Loom clock. |

A crash kills an embedded attempt's process. A remote attempt instead loses its lease,
and its worker is told `lease_expired`, as if it had died. Every fault fires once by
default (`times:`), on the first attempt of a step (`attempt:`), anywhere unless
`step:` or `workflow_id:` narrows it. Use the virtual clock (`Loom.Clock.virtual/0`, or
the development server's `/v1/dev/time`) to control partitions, backoffs and leases.

## In an Elixir test

```elixir
{Loom, id: "test", storage: :ets, fault_injection: true, operations: ..., authorization: ...}

{:ok, _} = Loom.Testing.inject_fault(i, %{kind: :crash, key: "charge", at: :after_call})
run = submit_payment(i)
{:ok, done} = Loom.Testing.await_status(i, ctx, run, :completed)

# The replacement attempt repeated the charge with the same idempotency key,
# so the provider charged once.
assert [%{fired: 1}] = Loom.Testing.faults(i)
```

`Loom.Testing.clear_faults/1` removes every fault.

## From JavaScript, Python or Go workers

Start `mix loom.serve`, then inject over HTTP: `POST /v1/dev/faults` with the fault as
JSON, `GET /v1/dev/faults` to see how often each fired, and `POST /v1/dev/faults/clear`.

```js
await client.injectFault({ kind: "crash", key: "charge", at: "after_call" });
```

```python
client.inject_fault({"kind": "partition", "duration_ms": 60_000})
client.advance_time(60_000)
```

From Go, or any other client, send the same JSON to `POST /v1/dev/faults`.

## What to test

- **Exactly-once effects.** Crash `after_call` on a payment or email step and check
  that the provider saw one effect: the replacement repeats the call with the same
  idempotency key (read-only and idempotent calls), or the run suspends for a person
  (`uncertain_mutation`), or a reconcile check settles it.
- **No repeated work.** Crash `after_commit` and check that the call is not run again.
- **Undo.** Fail a later step and check that the [saga](execution-primitives.md#sagas-undo-completed-work)
  refunds the charge. The [payment demo](../examples/payment_demo/README.md) does
  this with a real `SIGKILL` of a Python worker.
- **Zombie workers.** Lose a lease and check that the old worker's late result is
  refused while the step recovers.
- **Partitions.** Cut workers off longer than their lease and check that runs recover
  when the partition ends.

Temporal, Hatchet, Inngest and Trigger.dev offer time skipping and mocked activities
for tests; none ships a way to make the engine itself lose a result, a lease or its
workers at a chosen point of a real run.
