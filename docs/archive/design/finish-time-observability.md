# Finish-time observations

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

Status: implemented D4 slice, 2026-09-18. Public native/SDK queries and the dashboard
bucket retained current terminal outcomes by finish time. D4 remains open.

## Query and interpretation

`loom_query:history/3` / `Loom.history/3` requires `from_unix_ms`,
`before_unix_ms` and `bucket_ms`. Timestamps are nonnegative JSON-safe integers,
`from < before`, and bucket width is a positive integer. The interval is half-open;
at most 120 buckets are allowed. The last bucket may be shorter. Empty buckets
remain present. API schema version remains 1.

The index selects currently `completed`, `failed`, `rejected` and `cancelled` runs
by their stored finish timestamp, including runs created before the interval.
Suspended runs are not terminal finishes. Optional `search` uses the list query's
case-insensitive workflow name, ID and host-run-ID matching. `status` accepts the
same list statuses; a nonterminal status gives empty buckets. Exact instance/scope,
collection `list` and per-workflow `read` authority apply. Search and authorization
run on a consistent stored snapshot; host callbacks run outside storage transactions.

This is a projection of **current retained workflow state**, not an immutable event
or attempt ledger. A retry/continuation can remove a previous finish; subsequent
termination can put the run in a different bucket. Event retention does not remove
this metadata, while future workflow archival/deletion would remove observations.
There is no new archival or metric retention policy. Do not interpret these counts
as every historical transition or executor attempt, or as durable telemetry counters.

The response contains `summary` and `buckets`, `time_basis: finished_at`, range/width,
and its own `as_of_unix_ms`. Each summary/bucket has:

- `total` and `by_status` for the four terminal outcomes.
- `finishes_per_hour = total * 3_600_000 / interval_width_ms`. This is a normalized
  rate, including for the partial final bucket, not a rolling rate estimate.
- `failed_share_basis_points = floor(failed * 10_000 / total)`; `null` when empty.
  Rejection and cancellation remain separate outcomes in the denominator.
- `duration` with known/unknown counts, integer `mean_ms`, min/max and nearest-rank
  p50/p95 (`ceil(sample_count * percentile / 100)`). Empty samples return `null`.
  Duration is finish minus initial creation, including waiting/retries. Missing,
  invalid or reversed creation timestamps are unknown, never clamped to zero.

A terminal run with no valid finish timestamp cannot be assigned to any interval.
The query also reads such records in the selected scope/status, regardless of age,
then applies search/read filtering. `unplaced_terminal_count` reports their number;
`complete` is false when this is nonzero. They are excluded from interval totals,
rates, duration samples and buckets. `complete: true` describes timestamp coverage
of this retained snapshot; it does not prove full historical retention.

`scan_limit` is 1..10,000, default 10,000. It bounds known-time records in range plus
unknown-time terminal candidates **before search and per-workflow authorization**.
Overflow returns `query_limit_exceeded`, with no partial totals. Narrowing the range
cannot exclude unknown-time records. The fixed index seeks by scope and status;
it does not read unrelated workflow bodies. Standard response bounds still apply.

## Dashboard

The bookmarked UTC range applies separately to the creation cohort and the new
**Run finishes over time** panel. The latter renders up to 24 buckets with stacked
outcomes, normalized finish rate, failed share and p95 duration. The keyboard-
accessible **Inspect time buckets** disclosure provides exact UTC boundaries,
counts, rates and mean/p50/p95 with duration coverage. Open/closed state survives
LiveView patches. Missing timestamps and unavailable/oversized queries have explicit
notices; errors do not manufacture zero counts. Refresh and reconnect recheck access.

The finish query has its own snapshot time. It is not an atomic cross-panel snapshot
with creation totals, durable reservations or local worker observations. Read
revocation clears the view. No dashboard code reads private store tables.

## Store schema 4 and recovery

The fixed durable `loom_finish_index` ordered table stores raw keys
`{instance, scope, project_status, finish_time_or_unknown, workflow_id}` and one
schema-4 readiness marker per namespace. ETS has the equivalent unnamed index.
The store records raw metadata; the core owns terminal-status selection. Project
writes, scope/status/time changes and deletion update keys in the same transaction
as the project. Queries gather bounded keys before fetching project bodies and
validate that each body still matches its key. Mnesia holds a table read lock during
the snapshot; unrelated writers sharing this table can contend with large queries.

Schema-3 startup checks the existing creation/execution readiness markers, takes a
full pre-migration backup for nonempty project/execution namespaces, and atomically
rebuilds that namespace's finish keys and advances its marker. Older schemas migrate
through the same sequence. Backups are `loom-before-schema-4-*.backup` in the Mnesia
directory. Quiesce all writers sharing the store during upgrades. Schema-1/2/3
binaries reject the upgraded namespace; rollback uses the pre-upgrade full backup
and compatible binary under the [restore procedure](backup-restore.md).

Full backups must include `loom_finish_index`, `loom_workflow_index`,
`loom_execution_index`, scoped records/counters/schema markers, import receipts
where used, and matching host receipts/fences. Schema-4 startup refuses missing
finish readiness instead of reporting an empty history. Import receipt replay still
accepts older supported schemas; schema 4 requires all three index readiness markers.
A schema-3 backup without the finish table is rebuilt after full restore. Partial
restore, online rollback and arbitrary dirty index edits remain unsupported; readiness
is not a checksum proving completeness of every record.

## Evidence and limits

Native tests exercise both stores: cross-creation-range inclusion, half-open edges,
empty/partial buckets, nearest-rank durations, reversed clocks, missing finishes,
pre-policy scan limits, foreign scopes, read/list denial and concurrent status changes.
Store tests cover key moves/deletion/rollback, actual schema-3 backup restoration,
missing readiness and committed versus interrupted writes across three VMs. Import
checks preserve unknown finish coverage. SDK/host tests cover real terminal commands,
refresh, reconnect and revocation. Browser qualification covers keyboard disclosure
persistence and mobile overflow.

Run `MIX_ENV=test mix run ../../scripts/check_dashboard_history.exs` from
`packages/loom_dashboard`. The disposable fixture creates 100/1,000/5,000 workflows
per backend, all created before the selected interval, with foreign/denied records
and unknown finish timestamps. Twenty warm measured reads/renders follow one warmup.
It checks full and narrow queries, empty creation cohorts and bounded refusal. This
is a single-reader synthetic baseline, not a fleet SLA or multi-viewer load test.
Measurements and combined release evidence are in [validation](../validation.md).

The 2026-09-18 local run measured the following milliseconds (p50 / p95):

| Store | Stored workflows | Full finish query | Narrow 50 + unknown candidates | Render 24 buckets |
| --- | ---: | ---: | ---: | ---: |
| ETS | 100 | 0.94 / 1.58 | 0.35 / 0.42 | 0.72 / 0.76 |
| ETS | 1,000 | 13.46 / 16.74 | 0.44 / 0.52 | 0.71 / 0.76 |
| ETS | 5,000 | 170.85 / 253.63 | 0.71 / 1.18 | 0.92 / 1.18 |
| Mnesia | 100 | 2.60 / 3.24 | 1.52 / 1.65 | 0.83 / 1.21 |
| Mnesia | 1,000 | 28.01 / 34.04 | 1.13 / 1.45 | 0.72 / 0.94 |
| Mnesia | 5,000 | 262.63 / 493.35 | 1.83 / 3.37 | 1.18 / 3.76 |

At 5,000 records, ETS/Mnesia had 3,856/3,918 readable placed finishes and 35/40
readable unplaced records; generated IDs determine the denied subset. The fixed
24-bucket responses were about 7.8 KB. Backend table memory was 29.7/32.0 MB (whole
synthetic stores, not incremental index size). These query costs are material for
one-second polling with many viewers. No contention, polling fan-out, production
payload size, migration-time or external storage latency claim is qualified here.
Raw evidence: `/tmp/loom-d4-history-benchmark.json` and `.log`.
