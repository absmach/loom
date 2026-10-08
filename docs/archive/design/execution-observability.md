# Execution cohorts and local worker visibility

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

Implemented D4 slice, 2026-09-18. This describes the embedded local worker pool,
not a distributed executor inventory. The subsequent
[reservation slice](reservation-observability.md) adds indexed durable totals and
store schema 3. D4 remains open.

## Public query and authority

`Loom.list/3` and `Loom.aggregate/3` accept `include_execution: true`. Their
`aggregate.execution` (list) or `execution` (aggregate) adds current operation
step states and local worker observations for the entire matching creation
cohort, independently of page size or cursor. The default omits this projection.
Creation range, search, status, exact scope, instance isolation, candidate bounds,
current `list` authority and per-workflow `read` authority retain the
[cohort contract](workflow-aggregates.md). A host with a query-field allowlist
must accept `include_execution` when enabling this feature.

The separate `observe_capacity` action, with resource `#{instance_id => Id}`,
permits disclosure of the **shared instance worker and outstanding-operation limits**. Denying it does
not prevent authorized workflow counts. It never grants access to hidden workflow
identities, lease counts, budgets, process IDs, receipt references or operation
options. Host policies should explicitly decide who can see shared configuration.
Permission is checked on every query; the dashboard clears a revoked limit on
refresh. Already delivered browser content cannot be recalled.

## Projection and meaning

An available execution projection contains:

- `as_of_unix_ms`: time of the durable metadata snapshot shared with run totals.
- `operations`: sorted operation name/version pairs found in readable matching
  definitions. Each row has fixed `by_status` step counts: `waiting_dependencies`,
  `ready`, `running`, `completed`, `failed`, `cancelled`, `uncertain`, `unknown`.
  Missing or unrecognized metadata stays unknown. These are current steps, not
  historical attempts; retries are not counted as additional current steps.
- `waiting_gates`: gates whose stored state is `waiting_gate`. Gates use no local
  worker slot. Dependencies in a suspended/terminal run do not imply runnable work.
- `local`: service `status`, a separate `as_of_unix_ms`, visible `active` and
  `queued` leases, `max_workers` and `limit_visible`. Each operation row also has
  `active_local` and `queued_local`. A queue entry means that the local pool has
  accepted a waiting request. A `ready` step can still be awaiting admission.
- `remote_health: unknown` retains the remote-health boundary.
- `outstanding_reservations` now contains the separately timestamped, bounded
  [durable reservation projection](reservation-observability.md); the first local
  visibility slice returned `null` here.

The native capacity manager aggregates authorized workflow/task bindings. It
returns no raw lease structures. Workflow snapshots, host policy, and runtime
observations are sequential, not one cross-process atomic snapshot. The service
observation is current when handled; a local lease can change immediately after it.
The UI shows both timestamps and notes transitional differences. `available`
means the local service answered, not that remote workers are healthy.

The ceiling is shared by other cohorts and trusted scopes. **Never subtract visible
active counts from this ceiling to claim headroom.** A submitted remote operation
can outlive its local worker and hold a durable reservation after local activity
reaches zero. Inspect the attempt's existing capacity evidence for that reservation.
No admission, queue, cancellation, retry, accounting or persistence rule changes.

## Bounds and unavailable observations

The optional projection accepts at most 10,000 definition steps across readable
matching workflows, at most 256 distinct operation/version pairs and 256 KiB of
encoded response. Exceeding any bound returns
`execution: %{status: :query_limit_exceeded}` while preserving run rows and totals.
Narrowing the creation range or filters reduces this projection. The preceding
creation-candidate bound remains independent and can still reject the whole query.

The capacity manager scans at most 1,024 active requests and 10,000 queued requests
from selected workflows. It reads only selected workflow queues, not the entire
instance backlog. An oversized observation returns local `query_limit_exceeded`;
counts and timestamp become `null`, while stored states remain available. The
caller waits at most 250 ms for the capacity-service reply; timeout/service exit
becomes local `unavailable` with unknown counts, never zero or cached old values.
This is a service-call timeout, not an end-to-end query SLA: store locks, policy
callbacks, scheduling and indexed cohort reads retain their existing costs.

The original local-observation slice added no storage schema or table; its
reservation extension now uses the schema-3 execution index. Restart loses ephemeral local leases through
the existing recovery path and preserves stored uncertain step states. This query
does not reconstruct worker leases or release durable operation reservations.

## Dashboard and validation

Runs enables the projection and shows **Execution and local capacity**, with the
same fixed UTC range, search/status filters and all-page authority as its totals.
The operation table scrolls horizontally on narrow displays. Unknown service
values, denied configuration and oversized optional projections have distinct
states. Reconnect re-queries; revocation clears data through the existing read path.

Deterministic native tests cover ETS/Mnesia scope and per-workflow denial, shared
hidden occupancy, filters, pagination independence, limit revocation, service
timeout, real queue-to-running-to-idle transitions, restart uncertainty and
projection bounds. SDK/component/host/browser checks cover the public projection,
reconnect, unknown states, mobile layout and cleared access. The cohort benchmark
records optional-query and render timings at 100/1,000/5,000 stored workflows.
See the [validation record](../validation.md) for measured evidence.

[Finish-time buckets](finish-time-observability.md) and a separate
[host-reported executor inventory](executor-inventory.md) are now implemented.
The `remote_health: unknown` field here continues to describe what local leases can
establish; the independent host inventory supplies its own evidence and authority.
Instance navigation, telemetry, usage and concurrent-viewer qualification remain
later D4 work. This slice is not fleet-scale or distributed-worker qualification.

## Measured baseline

Before the reservation/index extension, a deterministic 20-sample warm-query run
on September 18, 2026, used synthetic
stored definitions at 100/1,000/5,000 rows, 10% foreign-tenant records and stable
per-workflow read denials. No operations or providers ran in this benchmark; the
sample's unrecorded step states are unknown. Qualification work shared the machine,
so these are informational local measurements, not isolated comparative benchmarks.

| Backend | Stored runs | Execution projection | List + execution p95 | Narrow query + execution p95 | Panel render p95 |
| --- | ---: | --- | ---: | ---: | ---: |
| ETS | 100 | available | 1.463 ms | 0.545 ms | 0.602 ms |
| ETS | 1,000 | available | 19.025 ms | 1.128 ms | 0.963 ms |
| ETS | 5,000 | step limit | 201.004 ms | 1.332 ms | 1.451 ms |
| Mnesia | 100 | available | 2.320 ms | 1.029 ms | 0.613 ms |
| Mnesia | 1,000 | available | 52.816 ms | 1.807 ms | 0.614 ms |
| Mnesia | 5,000 | step limit | 535.917 ms | 2.155 ms | 0.644 ms |

The narrow query covers at most 50 timestamp positions (at most 45 same-scope
candidates). At 1,000 stored runs, 791 readable three-step definitions produce two
operation/version rows. At 5,000, 3,946 ETS / 3,958 Mnesia readable definitions
exceed the 10,000-step cap; run totals remain valid and the execution panel shows
its limit. Those 5,000-row full-query/render timings are therefore **limit-path
measurements**, not a successful full execution projection. This does not establish
capacity for 5,000 concurrently executing workflows or multiple viewers.

Store-resident memory at 5,000 rows was 28,111,960 bytes (ETS) / 29,787,224 bytes
(Mnesia); this slice adds no stored records. These are store-table measurements,
not peak process/VM memory. The full list remains sensitive to cohort size, policy
latency and storage contention. One-second dashboard polling can multiply that
cost; representative concurrent-viewer and active-worker measurement remains open.
