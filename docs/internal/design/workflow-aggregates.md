# Workflow cohorts and aggregates

D4's first slice supplies authorized creation-cohort totals. It does not close D4.
Executor/capacity views, time ordering, throughput/latency buckets, usage aggregation,
telemetry and indexed bounded fleet queries remain subsequent work.

## Public contract

`loom_query:aggregate/3` and `Loom.aggregate/3` require a half-open creation interval:
`created_from_unix_ms <= created_at < created_before_unix_ms`. Both bounds are
nonnegative safe JSON integers, and the start must precede the end. Optional
`search` and `status` use the same matching rules as `Loom.list/3`. Pagination
arguments are not accepted by the aggregate endpoint.

```elixir
Loom.aggregate(MyApp.Loom, context,
  created_from_unix_ms: DateTime.to_unix(start_time, :millisecond),
  created_before_unix_ms: DateTime.to_unix(end_time, :millisecond),
  status: :failed
)
```

`Loom.list/3` accepts the same optional pair of time bounds. Omitting both preserves
its unbounded history behavior. Every list response now also includes `aggregate`,
computed from all matching authorized summaries **before** the page cursor/limit.
The page and totals use the same captured records, even if a workflow changes while
host policy is checking reads. Existing workflow-ID ordering/cursors are unchanged;
pages are fresh reads, not a frozen multi-request snapshot.

Both APIs check current `list` authority with the query as resource, enforce the
instance's store namespace and exact context scope, and check `read` authority for
each matching workflow ID. Denied workflows contribute neither counts nor durations.
There is no new authorization action. A host that restricts the shape of its `list`
resource must accept the new query fields for this feature. Policy callbacks run
outside retryable store transactions, must return promptly, and are checked on each
request. As with other reads, authority changes cannot recall already returned data.

The projection contains:

- `total` and `by_status`, including zero counts for all eight public run statuses.
- `as_of_unix_ms`, captured with the metadata read, before read-policy callbacks.
- `time_basis: :created_at` and the bounds (`:null` for unbounded list queries).
- `terminal_duration`: `known_count`, `unknown_count`, `mean_ms`, `min_ms`, `max_ms`.
  Duration samples include only completed, failed, rejected and cancelled runs.
  Active, waiting, cancelling and suspended runs are excluded. Missing terminal
  durations remain unknown. The mean is rounded down to whole milliseconds; all
  three duration values are `:null` when there are no known samples.

These are **current outcomes of runs created in the interval**, not completion
throughput during the interval or reconstructed historical state at its end. No
costs, payloads, receipts, private execution data or hidden-workflow counts appear.
Mnesia captures the candidate records in one transaction. ETS retains its existing
ephemeral backend semantics; it does not gain Mnesia's concurrent snapshot guarantee.
Event pruning does not change these metadata-based aggregates.

## Dashboard behavior

Runs uses the list response's aggregate rather than counting the displayed page.
The initial window is the preceding 24 hours, with a fixed upper bound established
when entering the view. Search/status navigation and page links retain explicit
`from`/`to` UTC values in the URL; these bookmarks survive refresh/reconnect.
Outcome changes continue polling within that fixed creation cohort. Newer runs
require moving the range forward with **Latest 24 hours** or **Apply range**.
Opening a bare `/loom` URL establishes a fresh default window.

Date editing has a separate submit form so an unfinished input cannot trigger a
search. Minute/second precision is accepted; malformed/reversed ranges fail closed.
Cards cover all pages, terminal durations show their evidence coverage, and the
read timestamp labels freshness. Errors/revoked access clear both rows and totals.
The dashboard reads only public SDK projections.

## Measured initial cost and limits

Run from `packages/loom_dashboard`:

```sh
MIX_ENV=test mix run ../../scripts/check_dashboard_cohort.exs
```

The disposable fixture stores 100, 1,000, then 5,000 completed workflow metadata
records in each backend. Ten percent belong to another tenant; a deterministic
per-workflow policy denies IDs beginning with two hash prefixes. It validates
expected counts before timing 20 warm reads/renders per size. No tasks, payload
history, actual execution, providers or preview servers participate. Component
rendering measures server HTML generation, excluding HTTP, LiveView transport and
browser layout. Store memory is resident table memory (including Mnesia schema),
not peak request heap. Directory size includes Mnesia files/logs at sampling time,
not a compacted long-term storage forecast.

Measured on Linux, Elixir 1.20.2 / OTP 29, 2026-09-18:

| Backend | Stored runs | Readable runs | Aggregate p95 | Page + aggregate p95 | 20-row render p95 | Store memory |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| ETS | 100 | 78 | 0.88 ms | 0.82 ms | 0.55 ms | 0.55 MB |
| ETS | 1,000 | 791 | 13.88 ms | 14.81 ms | 0.67 ms | 5.33 MB |
| ETS | 5,000 | 3,946 | 153.64 ms | 143.94 ms | 1.04 ms | 26.55 MB |
| Mnesia | 100 | 76 | 2.50 ms | 2.21 ms | 0.80 ms | 0.57 MB |
| Mnesia | 1,000 | 791 | 48.61 ms | 45.19 ms | 0.87 ms | 5.55 MB |
| Mnesia | 5,000 | 3,958 | 306.50 ms | 332.22 ms | 1.12 ms | 27.67 MB |

Decimal MB; Mnesia directory sizes were 0.27 / 2.55 / 12.39 MB. Responses stayed
about 9.7 KB and HTML about 28.5 KB at 5,000 rows because only 20 rows are rendered.
Evidence: `/tmp/loom-d4-cohort.json` (raw command output `/tmp/loom-d4-cohort.log`).

This implementation scans the instance's project metadata, checks matching read
permissions and sorts visible page candidates. It has no indexed scan bound or
query deadline. The measured scan cost and table-memory growth are a baseline,
not a fleet-scale qualification. One-second dashboard polling and multiple viewers
multiply this work; the next query milestone must address indexing/bounds and
stable time ordering before claiming large-fleet capacity. Slow host policies add
their own latency. No authority-blind shared aggregate cache is introduced.
