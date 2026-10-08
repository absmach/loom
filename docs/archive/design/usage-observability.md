# Creation-cohort usage accounting

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

D4's seventh slice adds current accounting totals over every retained attempt of
readable matching workflows. It reuses durable budget settlement and correction
records and the schema-3 attempt index; the store remains schema 4. It changes no
admission, settlement, retry, retention or recovery behavior.

## Query contract

Set `include_usage: true` in `Loom.list/3` or `Loom.aggregate/3` (native
`loom_query:list/3` / `aggregate/3`). The optional `usage` field appears in the
aggregate, independently of `include_execution`. Existing callers remain unchanged.

```elixir
Loom.aggregate(instance, context,
  created_from_unix_ms: from,
  created_before_unix_ms: before,
  include_usage: true,
  attempt_scan_limit: 10_000
)
```

The creation interval, exact scope, search and current workflow status select the
cohort. Native collection `list` and per-workflow `read` authority apply before
attempt retrieval. This uses the same permission as individual attempt budget
projections, without a new usage permission or instance-wide financial disclosure.
Page cursors and page size do not affect totals. Failed, cancelled and superseded
attempts remain included; step retry never removes the previous attempt's charges.
An attempt's finish or receipt date does not determine membership. Changing run
filters changes the cohort, while later receipts/corrections can change its current
accounting. This is not spending during the interval, a historical invoice ledger,
or a prediction of future costs.

Workflow membership comes from the captured run metadata. The accounting read is a
subsequent coherent store transaction, with a separate `as_of_unix_ms` timestamp and
an ownership recheck. Host policy runs outside retryable transactions. Scope moves
or deletion between reads yield `status: cohort_changed` without amounts. As with
other cohort queries, current policy is checked on every request; revocation cannot
recall already returned data. The independently requested execution/reservation
projection may have a different observation time.

## Values and uncertainty

An available projection has `status: available`, `time_basis: workflow_created_at`,
`as_of_unix_ms`, and these fields:

| Field | Meaning |
| --- | --- |
| `total_attempts` | Every stored attempt in the authorized cohort |
| `verified_count` | Attempts with a settled effective amount, including verified zero |
| `reserved_count` | Admitted attempts still awaiting verified usage, even with a zero reservation |
| `unaccounted_count` | Attempts without the microunit accounting contract; no inferred zero |
| `released_count` | Budgeted attempts released before dispatch |
| `denied_count` | Attempts denied budget admission |
| `overrun_count` | Verified effective charges currently exceeding their original reservation |
| `corrected_count`, `correction_count` | Attempts with corrections, and total correction entries |
| `verified_usage_microunits` | Sum of effective verified charges; null if there are no verified attempts |
| `reserved_microunits` | Sum of unresolved reservations, zero when none are held |
| `complete` | No reserved or unaccounted attempts remain in this retained cohort |
| `total_usage_microunits` | Verified sum only with complete coverage; otherwise null |

The five mutually exclusive coverage counts (verified, reserved, unaccounted,
released, denied) sum to `total_attempts`. Overruns and corrections are subsets of
verified attempts. A correction contributes its final absolute amount exactly once;
it does not add to the original settlement. Released and denied budget attempts
contribute no charge. A valid empty cohort has complete coverage and total zero,
but no verified sample. Unbudgeted/older attempts remain unaccounted, even when the
host currently enables budgets; legacy floating-point costs are never imported.
Disabling budgets does not hide previously stored settlements or reservations.

Amounts use the persisted host microunit denomination. No currency symbols, token
prices, conversions, receipt references, outputs, actor information, per-attempt
identifiers, instance limits or headroom appear in the projection. Unknown usage is
not estimated from a reservation. A fully accounted retained cohort does not imply
that future workflow work is free or that external effects have stopped.

## Bounds and storage

The existing creation-candidate limit applies before workflow filtering. Independently,
`attempt_scan_limit` accepts 1..10,000 (default 10,000) and bounds all retained
attempts of matching readable workflows. The attempt index avoids scanning unrelated
attempt histories. Overflow produces only `usage: %{status: query_limit_exceeded}`;
run totals remain available and no partial financial sums are returned. Aggregate
verified/reserved sums above 9,007,199,254,740,991 produce only
`status: amount_limit_exceeded`, preserving exact JSON integers. No float fallback
or saturation is used. Narrow the cohort to inspect smaller totals.

These bounds are not a wall-clock or total VM-memory SLA. Policy latency, project
size and index contention still matter. Execution and usage currently perform
independent bounded attempt reads when both projections are requested. No cache,
background aggregation, extra durable table, migration or new write path is added.
Event pruning does not remove attempt accounting; full qualified backups retain
it. Arbitrary archival/deletion, legacy import, receipt expiry and loss of durable
state remain subject to the existing D3 lifecycle boundaries.

## Dashboard

Runs now shows **Usage** for the selected creation cohort across all pages:
verified usage, unresolved reservations, total usage, coverage, overruns, corrections
and the accounting read timestamp. Unknown amounts show **—**; verified zero shows
**0**. Oversize or changed-cohort reads replace amounts with a status. Refresh and
reconnect reread current authority and accounting, while denied run access clears
both rows and usage. The panel uses only the public SDK and the existing responsive
cards; no new control or paid provider call is introduced.

## Measurement — 2026-09-19

From `packages/loom_dashboard` run:

```sh
MIX_ENV=test mix run ../../scripts/check_dashboard_usage.exs
```

Disposable ETS/Mnesia fixtures create 100/1,000/5,000 workflows with three attempts
each: queued and uncertain reservations of 20 microunits, and a verified completed
charge of 7. One in ten workflows belongs to another tenant; a per-workflow policy
also hides selected IDs. Twenty warm query/render samples include current authority.
The narrow creation window spans the final 50 positions. The explicit refusal uses
an attempt bound of 25, after reading and authorizing the workflow cohort.

| Backend | Stored runs / attempts | Authorized attempts | Full query p95 | Narrow query p95 | Refusal p95 | Table memory |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| ETS | 100 / 300 | 237 | 0.61 ms | 0.49 ms | 0.45 ms | 0.70 MB |
| ETS | 1,000 / 3,000 | 2,379 | 8.60 ms | 0.34 ms | 3.38 ms | 6.63 MB |
| ETS | 5,000 / 15,000 | 11,721 | 61.97 ms | 0.38 ms | 53.53 ms | 32.97 MB |
| Mnesia | 100 / 300 | 228 | 3.83 ms | 1.77 ms | 1.27 ms | 0.83 MB |
| Mnesia | 1,000 / 3,000 | 2,313 | 50.83 ms | 1.65 ms | 14.07 ms | 7.98 MB |
| Mnesia | 5,000 / 15,000 | 11,682 | 183.99 ms | 2.67 ms | 91.63 ms | 39.83 MB |

Both 5,000-run full reads refuse usage totals because their authorized attempt
histories exceed 10,000. They still return run totals; these are refusal timings,
not timings for successfully summing 15,000 attempts. Successful server component
render p95 is 0.005–0.008 ms, with about 1.7 KB of HTML; the whole aggregate
response is 768–775 bytes. These samples preceded the final panel-spacing adjustment. Memory is resident store tables (decimal MB), not peak
request heap or disk growth. No actual workers, network probes, paid providers,
concurrent viewers or existing preview stores participate. Wider concurrency and
production host-policy latency remain unqualified.

Evidence: `/tmp/loom-d4-usage-benchmark.json` and corresponding `.log`.
