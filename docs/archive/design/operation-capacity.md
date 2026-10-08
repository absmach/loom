# Durable outstanding-operation capacity

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

Status: implemented D3 checkpoint, 2026-09-17. Budget accounting, retry/resume,
production remote delivery and fleet capacity metrics remain separate work.

## Host configuration

```elixir
{Loom,
 id: "product-workflows",
 storage: :mnesia,
 capacity: %{max_workers: 4, max_outstanding: 20},
 # host operations and authorization ...
}
```

`max_workers` bounds local worker leases. Optional `max_outstanding` bounds admitted
operation attempts across the instance, including queued attempts and remote work
whose local submission has ended. It defaults to `infinity`; finite values are
integers from 0 through 1,000,000. Zero closes new operation admission. This is an
operation count, not a currency/token budget or a remote executor utilization metric.
Host startup configuration seeds the initial ceiling.
[Runtime admission commands](runtime-outstanding-capacity.md) now change the durable
setting for new admissions without cancelling existing work; later startup defaults
do not override it. Historical limits in
attempt evidence are the limits at admission, not the current configuration.

## Atomic reservation and release

The durable execution record is the reservation. Inside the transaction that writes
the queued attempt and event, the scheduler counts outstanding attempts and checks
the ceiling. At capacity, it records `operation_capacity_denied` and a denied
attempt; the step/run fails without invoking an adapter or waiting for capacity.
There is no automatic retry of this denial. Workflow submission is still accepted;
capacity is checked separately when each operation becomes ready. Duplicate workflow
commands return their original workflow and do not create another reservation.

The same rules apply across trusted scopes sharing the instance. Admission reads
only that instance's store. Public attempt evidence exposes no other workflow's
identity, count, receipt or work reference.

Queued/running attempts count. A dispatched uncertain attempt continues counting
through local timeout, cancellation, process death, host unavailability, failed
inspection and restart. `running`, `uncertain` and even verified `safely_retryable`
inspection outcomes retain the slot: transferring a retry-safe reservation to a
new attempt is part of future retry semantics. Terminal completed/failed/cancelled
attempts release the reservation through their existing atomic settlement. A local
read-only synchronous worker's confirmed cancellation can also release its slot.
A cancelled queued attempt, or an interrupted queued attempt with no committed
intent, releases capacity because it was never dispatched. A committed intent with
no confirmed result remains held even if the host may never have been called.

Synchronous task transitions commit before acknowledging the caller. A storage-lock
regression test prevents `gen_statem` reply actions from acknowledging dispatch
before the state-entry persistence callback. Intent and reservation evidence must
be durable before the scheduler can invoke external work.

Release is derived from persisted attempt state, not a separate decrement. Replayed
commands/checks cannot release twice. Pre-existing queued/running or dispatched
uncertain attempts count when enabling a finite limit, including old records without
reservation metadata. Legacy uncertain records with missing intent evidence also
remain held; absence of old evidence cannot prove no dispatch. Restart never clears or recreates the reservations. ETS has
these in-process semantics but remains explicitly ephemeral.

## Dashboard and public projection

Workflow attempt summaries and `Loom.attempt/5` expose `capacity`:

- `status`: `held`, `released` or `denied`.
- `reason`: `unresolved_operation`, `settled_operation`, `not_dispatched` or
  `outstanding_limit_reached`.
- `limit_at_admission`: integer, or `null` for unlimited/legacy unknown configuration.

The attempt's **Operation capacity** panel explains a held reservation and a denied
attempt that was never dispatched, then shows release after verified recovery. It
does not expose a retry/resume action. A settled reservation is not evidence that
provider usage was zero, that remote cleanup was complete, or that money was refunded.

## Qualification and limits

Native tests race eight admissions on ETS and Mnesia, preserve reservations through
Mnesia reopen and local remote cancellation, count older records, distinguish queued
from dispatched work after restart, reject invalid configuration, and verify terminal
release versus retained uncertainty. Rejected recovery authority and replay cannot
free extra capacity. Independent instances remain isolated. SDK and dashboard tests
exercise the same projection; a browser checks recovery, reload and mobile layout.
The host recovery script uses two VMs with abrupt exit: three unresolved operations
fill a finite ceiling after restart; verified recovery frees capacity for new work.

Admission currently scans scoped execution records under the store transaction.
This is a correctness foundation, not a fleet throughput/latency or retention
qualification. Fair durable waiting and admission throughput qualification remain open. Runtime capacity commands are now
implemented in the linked contract. Existing legacy cost-report
APIs are not an operation budget-reservation contract.

Opt-in [microunit budgets](operation-budgets.md) now account for reserved and verified
usage independently of outstanding-operation slots. A settled operation can release
its capacity slot while unknown usage keeps its budget reserved.

The D4 [execution cohort panel](execution-observability.md) now observes local
worker leases separately from durable attempt reservations. Its shared worker
ceiling requires `observe_capacity` authority, and its visible-cohort counts must
not be used to infer headroom. The [durable reservation cohort](reservation-observability.md) now sums the same
per-attempt rules through bounded indexed reads; its own observation time and
limits remain separate from local worker activity.
