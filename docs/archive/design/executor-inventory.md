# Host-reported executor inventory

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

Status: implemented D4 slice, 2026-09-19. This supplies a read-only inventory and
freshness-aware health/capacity view. It does not register workers, discover a fleet,
route work or infer health from workflow outcomes. D4 remains open.

## Host contract

Configure a native instance / `Loom` child with:

```elixir
executor_inventory: %{
  module: MyHost.ExecutorInventory,
  options: %{},
  stale_after_ms: 30_000
}
```

`Loom.ExecutorInventory` defines `snapshot(context, options)`. Native hosts implement
the corresponding `loom_executor_view` callback. The callback receives trusted query
context and private provider configuration, and returns:

```elixir
{:ok, %{
  schema_version: 1,
  observed_at_unix_ms: collection_observed_at,
  executors: [%{
    executor_id: "receiver-incarnation-123",
    name: "Document executor",
    scope: %{application: "product", tenant: "tenant-a", resource: "documents"},
    health: :healthy,
    observed_at_unix_ms: executor_observed_at,
    active: 0,
    max_concurrency: 4
  }]
}}
```

Required row fields are ID, name, exact scope and reported health (`healthy`,
`degraded`, `unhealthy`, `unknown`). Observation time and finite activity/concurrency
counts are optional; **omit** unknown fields. Times/counts are nonnegative JSON-safe
integers. Names/IDs have the normal 256-byte identifier bound. There are at most
128 rows and 64 KiB encoded provider data, before scope/authority filtering.
Duplicate scope/ID pairs, extra fields, unsupported versions, invalid types or an
oversized response invalidate the complete report. There are no truncated counts.
Provider errors/exceptions do not expose their private reason or configuration.

Host providers own authentication, identity/incarnation lifecycle, observation
collection, caching, clock discipline and probe rate limits. Use a cached bounded
snapshot in production. A callback must be read-only; it must not dispatch, inspect
operation effects, cancel, reconcile or resume work. A health request is not an
authorization to act on workflows. No network address or transport is chosen by
the engine. Private endpoints, handles, credentials and receipt references do not
belong in the report. Public name/ID are host-approved display identifiers.

## Public query and authority

`loom_query:executors(Instance, Context, #{schema_version => 1})` and
`Loom.executors(instance, context)` query this inventory independently of workflow
creation/finish intervals, search, status or pagination. They touch no workflow or
attempt records. The current host policy must allow:

- `observe_executors`, with resource `%{instance_id: id}`, before the provider is
  called and again before releasing the resulting view.
- `observe_executor`, for each exact-scope row, with resource
  `%{instance_id: id, executor_id: id, scope: scope}`.

Other scopes and denied rows disappear without names, metrics or hidden totals.
The engine applies these checks even when the provider prefilters its snapshot.
These permissions cover the row's reported shared executor metrics; they are
separate from `observe_capacity`, which discloses local/shared engine admission
ceilings. They grant no workflow/attempt access. Host policy callbacks remain
synchronous and must return promptly; these are not an atomic policy snapshot.

The successful result has API `schema_version: 1`, `status`, `as_of_unix_ms`,
provider `observed_at_unix_ms`, `stale_after_ms`, collection `freshness`, and sorted
`executors`. Collection status is `available`, `not_configured`, `unavailable`, or
`invalid_response`. Only `available` includes rows. Denied collection authority is
an ordinary `forbidden` error. A valid empty report means no visible reported
entries, not proof that no physical executors exist. Report completeness and
physical fleet discovery remain host responsibilities.

## Freshness and failure boundaries

The configured expiry is 100..300,000 ms (default 30,000). A timestamp at least that
old is `stale`; a timestamp later than query time is `clock_skew`; a missing row
timestamp is `unknown`. Otherwise it is `fresh`. An expired/future collection makes
all its rows non-current even if an individual row looks recent. Hosts must not
refresh cached collection timestamps to conceal old row evidence.

Each row distinguishes effective `health` from `reported_health`. Effective health
becomes `unknown`, and activity/concurrency become `null`, for any non-fresh row.
The last reported health and its timestamp remain explicitly labelled. A fresh
report may also honestly report `unknown` health. Finite zero counts differ from
missing counts. Never subtract activity from the reported limit to promise free
slots: executors can serve other scopes and reports can change immediately.
Even a healthy report does not prove progress of any particular job; losing contact
does not prove that a job stopped, nor release a durable reservation.

Each query uses one short-lived guardian and callback worker. The callback has a
250 ms deadline and a 1,048,576-word maximum process heap (8 MiB on a 64-bit VM;
this is not a total VM/off-heap memory quota). Callback failure, timeout or heap
termination produces unavailable data. The guardian kills the callback if the
querying process exits; aliases discard late replies. A 350 ms outer wait bounds
the provider-wait path under normal scheduling. Host policy, supervisor lookup and
scheduler delays are outside this bound, so it is not an end-to-end query SLA.
Callbacks are isolated from the workflow supervision tree and cannot trigger its
restart through a callback failure. Trusted callbacks must manage any children or
external resources they create; killing a callback is not an external-effect fence.

There is no engine-side cache, poller, background probe or persistent health record.
Refresh requests call the provider again. A failed read clears previous UI data
rather than retaining a healthy label. Restart/restore requires a new provider read;
the engine does not reconstruct healthy executors from stored attempts. The store
remains schema 4; inventory adds no tables, migration or command receipts.
Concurrent viewers multiply provider reads; hosts own shared caching/rate limiting.
Representative production polling/fleet load qualification remains open.

## Dashboard and remote example

The Runs page adds **Remote executors**, marked **Authorized scope · current
observations**. It displays current health, freshness, report time, activity and
limit, plus last reported health when stale. The table scrolls on mobile. Protocol timestamps outside the calendar library's
range remain visible as epoch milliseconds rather than crashing rendering. The
collection timestamp/expiry and independent filter semantics are explicit.
Not-configured, denied, malformed, unavailable and valid-empty states are distinct.
Refresh/reconnect reauthorize; denial removes old rows without removing permitted
workflow totals. Losing dashboard read access clears the whole view.

The dashboard host shows deterministic examples labelled **Demo executor**: healthy,
degraded, stale and missing heartbeat. They are not real remote workers.

The authenticated [remote host](../../../examples/remote_host/README.md) adds a
read-only `health` request using the existing HMAC frame, receiver identity, fresh
nonce, request digest and bounded loopback transport. Both sender and receiver check
current health permission, separately from native inventory permissions. The receiver
answers only for its pinned instance/exact scope. `healthy` means the authenticated
receiver processed this request with Mnesia running; it is not a job-progress,
capacity or downstream dependency assessment. Activity/concurrency remain unknown.
The transport key stays in the host sender, outside Loom instance configuration.
This example probes on demand; a production integration should serve maintained
observations. No outbox entry, effect receipt, draft, reservation or operation
attempt changes through health reads. The existing loopback-only, unencrypted
transport limits remain in force.

## Qualification

Native tests cover scope/read filtering, current and last-reported health, stale
collection/row clocks, missing/future clocks, zero/unknown capacity, 128/129-row
boundaries, oversized/duplicate/malformed reports, callback failure/deadline/reader
exit, revocation during collection and invalid options. SDK/component/host tests
cover public authorization, no-config/unavailable/empty states, workflow-filter
independence, refresh/reconnect and revocation. Authenticated receiver tests cover
wrong keys/pins, wrong scope/instance, sender/receiver/native denial, no delivery
side effects and receiver loss. The multi-VM fixture checks receiver identity and
healthy observations on every sender boot across receiver restart. Browser checks
verify stale capacity, scope inventory under workflow filters and mobile overflow.

From `packages/loom_dashboard`, run:

```sh
MIX_ENV=test mix run ../../scripts/check_dashboard_executors.exs
```

It measures 20 warm reads and component renders at 1/32/128 reported rows, with
foreign/denied rows and stale observations. This cached synthetic single-viewer
baseline includes no network or real probes. See [validation](../validation.md)
for measurements and combined release evidence.

The 2026-09-19 cached fixture measured milliseconds (median / p95):

| Reported rows | Visible rows | Inventory query | Component render | Response / HTML bytes |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 1 | 0.017 / 0.028 | 0.011 / 0.014 | 343 / 2,063 |
| 32 | 26 | 0.169 / 0.190 | 0.115 / 0.122 | 4,934 / 12,754 |
| 128 | 103 | 0.576 / 0.592 | 0.502 / 0.565 | 19,177 / 45,869 |

These measurements exclude workflow queries, network probes and real policy costs.
They establish a bounded cached-provider baseline, not a fleet polling capacity or
latency guarantee. Evidence: `/tmp/loom-d4-executors-benchmark.json` and `.log`.
