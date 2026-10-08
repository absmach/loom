# Workflow cohorts and aggregates

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

D4's first slice supplies authorized creation-cohort totals. It does not close D4.
The second slice adds a transactional creation index, bounded candidate reads and
newest-first cursors. Executor/capacity views, throughput/latency buckets, usage
aggregation and telemetry remain subsequent work.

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
the absence of a time filter; the candidate limit still applies. Every list response now also includes `aggregate`,
computed from all matching authorized summaries **before** the page cursor/limit.
The page and totals use the same captured records, even if a workflow changes while
host policy is checking reads. Default SDK workflow-ID ordering/cursors are
unchanged. Use `order: :created_desc`
and `cursor: page.next_cursor` for descending `{created_at_unix_ms, workflow_id}`
ordering. Do not combine it with `after_id`. Cursors are opaque, bounded JSON/base64
values bound to instance, exact scope, creation range and search/status filters.
Changing any binding returns `invalid_cursor`. They carry no authority; another
actor still gets fresh per-workflow read checks. Page size and scan limit may change
without invalidating a cursor. Pages are fresh reads, not a frozen multi-request
snapshot: new runs newer than the cursor do not shift later pages, but aggregates
reflect current matching runs. Status/read-authority changes may change membership.

Both APIs check current `list` authority with the query as resource, enforce the
instance's store namespace and exact context scope, and check `read` authority for
each matching workflow ID. Denied workflows contribute neither counts nor durations.
Basic run aggregates need no additional authority. The optional
[execution projection](execution-observability.md) uses separate `observe_capacity`
authority to disclose the shared worker limit. A host that restricts the shape of its `list`
resource must accept the new query fields for this feature. Policy callbacks run
outside retryable store transactions, must return promptly, and are checked on each
request. As with other reads, authority changes cannot recall already returned data.

Both APIs also accept `include_execution: true`; the optional `execution` field
adds bounded operation step states and local worker observations for the same
authorized cohort. Its own limit/unavailability does not replace the run totals.
See the [execution contract](execution-observability.md) for timestamps and bounds.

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
payloads, receipts, private execution data or hidden-workflow counts appear.
Opt-in `include_usage: true` adds current [usage accounting](usage-observability.md)
for all stored attempts of the selected cohort, with a separate read timestamp,
effective verified microunits and explicit unknown coverage. It uses the existing
list/read authority and `attempt_scan_limit` independently of execution observations.
Mnesia captures candidates in one read transaction; ETS serializes its store
operations for a coherent in-process read, but remains ephemeral. Neither backend
runs host policy callbacks under its storage lock.
Event pruning does not change these metadata-based aggregates.

## Dashboard behavior

Runs uses the list response's aggregate rather than counting the displayed page.
The initial window is the preceding 24 hours, with a fixed upper bound established
when entering the view. Search/status navigation and page links retain explicit
`from`/`to` UTC values in the URL; these bookmarks survive refresh/reconnect.
Outcome changes continue polling within that fixed creation cohort. Newer runs
require moving the range forward with **Latest 24 hours** or **Apply range**.
Opening a bare `/loom` URL establishes a fresh default window.

The dashboard defaults to newest-first cursors. Existing `after` ID bookmarks
remain usable with their original ordering. A cursor error leaves the first-page
link and range controls available; a range limit error shows no totals or empty-run
claim, and asks for a narrower time range.

Date editing has a separate submit form so an unfinished input cannot trigger a
search. Minute/second precision is accepted; malformed/reversed ranges fail closed.
Cards cover all pages, terminal durations show their evidence coverage, and the
read timestamp labels freshness. Errors/revoked access clear both rows and totals.
The dashboard reads only public SDK projections.

## Initial measurement baseline (before the index)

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

The first slice scanned the instance's project metadata. The second slice replaces
that path as described below; these figures remain the recorded pre-index baseline.

## Indexed reads and bounds

The store maintains an ordered index keyed by instance, exact scope, creation time
and workflow ID. Project writes, key moves and deletion update it in the same
transaction as the authoritative record. Query traversal starts at the exclusive
upper bound and stops at the lower bound, scope boundary or candidate limit.
The index contains references only; current metadata is still read from its source.
No authority-blind cached counts or duplicated payloads are introduced.

`scan_limit` accepts 1 through 10,000 and defaults to 10,000 for both list and
aggregate queries, including unbounded legacy list calls. It limits **all candidates
in the scope/time range before search, status and per-run authorization**, so denial
or a selective search cannot silently yield partial totals. A query may inspect
one extra key to detect overflow; overflow returns only `query_limit_exceeded`.
Mnesia collects keys before reading any full records, avoiding quadratic transaction
bookkeeping from interleaving ordered traversal with growing record-read locks.

This is a row/traversal bound, not a wall-clock or request-memory deadline. Record
size, store contention and synchronous host policy latency still matter. Mnesia
holds a shared index-table read lock for the captured cohort, temporarily blocking
key insertion/removal across namespaces. Metadata/status updates with unchanged
keys need no index write. Large cohorts, many viewers and one-second polling still
need production workload evaluation; partitioned indexes and incremental aggregate
projections remain possible follow-up work.

## Store schema 2 and recovery

The ordered `loom_workflow_index` Mnesia table is durable and belongs in every full
backup/manifest alongside scoped records, counters, schema markers and host evidence.
It has a readiness marker for each upgraded namespace. Opening schema 2 with a missing index table or namespace readiness marker fails
closed rather than reporting zero runs. This does not detect every individually
missing/corrupt index row: the host's full-backup inventory and trusted manifest
remain necessary. Partial restores and direct/dirty writes to engine tables are
unsupported.

Opening an existing schema-1 namespace rebuilds its index, then atomically advances
its marker to schema 2. A nonempty namespace gets a full Mnesia backup named
`loom-before-schema-2-*.backup` before migration. Schema-0 records first undergo the
existing schema-1 normalization/backup, then the index migration. Original records,
IDs, receipts and counters are preserved. Migration is a startup operation and is
not subject to query scan limits. Quiesce writers and budget time/disk space for the
full backup and index build; no live mixed-version deployment is qualified.

Old schema-1 binaries refuse schema-2 namespaces, preventing writes that would skip
index maintenance. Downgrades require the host's validated backup/restore procedure,
not editing a schema marker. A schema-1 backup can be restored and indexed on opening;
supported offline imports maintain the index transactionally and their original
import receipts remain replayable across migration. Future schemas remain rejected.
The API envelope version remains 1; the store schema version is a separate contract.

## Indexed measurement (2026-09-18)

The same fixture now spreads creation times over distinct milliseconds so it can
measure a final 50-position time window in addition to the full cohort. One in ten
rows is in another tenant; per-ID policy denies the same prefixes as before. The
50-position window therefore contains at most 45 scope candidates before read
policy. Refusal uses the full range with `scan_limit: 25`. Each figure is p95 of
20 warm measurements, including current authority checks; no provider work runs.

| Backend | Stored runs | Full page + totals | Narrow window aggregate | Bounded refusal | Store memory |
| --- | ---: | ---: | ---: | ---: | ---: |
| ets | 100 | 0.67 ms | 0.27 ms | 0.13 ms | 0.58 MB |
| ets | 1,000 | 21.13 ms | 0.69 ms | 0.18 ms | 5.65 MB |
| ets | 5,000 | 209.83 ms | 0.97 ms | 0.16 ms | 28.11 MB |
| mnesia | 100 | 3.56 ms | 1.05 ms | 0.36 ms | 0.61 MB |
| mnesia | 1,000 | 44.01 ms | 2.02 ms | 0.22 ms | 5.98 MB |
| mnesia | 5,000 | 476.30 ms | 1.80 ms | 0.30 ms | 29.79 MB |

At 5,000 rows, narrow Mnesia reads measured **1.80 ms p95** and refusal **0.30 ms**.
Indexing is not a universal full-cohort speedup: that path measured **476.30 ms**
versus **332.22 ms** in the first slice's baseline, with table memory increasing
from 27.67 MB to 29.79 MB. These local samples are not a statistical performance SLA;
creation-time distribution differs and wider reads still fetch every candidate.
The index primarily makes small selected windows independent of unrelated history
and gives deterministic candidate limits. Request memory and multi-viewer contention
need further production-profile measurement.

Evidence: `/tmp/loom-d4-index-cohort-final.json` and corresponding `.log`.
The initial indexed prototype interleaved `mnesia:prev/2` with individual record
reads; profiling the local OTP implementation identified growing transaction-store
scans. Gathering keys first reduced the observed full-range Mnesia p95 from about
1.09 seconds to 0.48 seconds while preserving transactional reads and policy checks.
