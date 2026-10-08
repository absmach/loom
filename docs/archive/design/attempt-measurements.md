# Retained attempt measurements and workflow token totals

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

This contract retains effective absolute, unverified measurements per attempt,
independently of the rolling activity window. The native engine knows only generic
counter names, units and nonnegative integer values. CLI token parsing and the
dashboard's token labels remain outside the engine. Financial settlement is unchanged.

## Producer contract

The executing local operation receives a synchronous `loom_measurements` callback.
The Elixir API is:

```elixir
Loom.Measurements.report(options, %{
  schema_version: 1,
  status: :reported,
  counters: [%{name: "input_tokens", unit: "tokens", value: 123}]
})
```

This is one **absolute report for the whole attempt**, never an increment or a
per-message delta. Multiple underlying calls must be combined by the producer
before declaring an absolute report. Names and units are 1–64 lowercase ASCII
letters, digits, dots, underscores or hyphens. At most 16 unique counter names
are accepted, with integer values from zero through 9007199254740991. No free text,
provider payload, model identity, credentials or reasoning content is accepted.

`status: :unknown` requires an empty counter list. `:not_applicable` also requires
an empty list and explicitly declares that this operation has no work applicable
to the measurement contract. It is not inferred from a missing report. A reported
counter can be zero; a missing counter stays unknown even when other counters in
the same report are known. The host must grant `:report_measurements` separately
and can examine the proposed report in `resource.measurements` before storage.

In the worker callback, the first valid report is immutable. A repeated identical report returns the same
digest with `duplicate: true`, regardless of counter ordering. A different valid
report marks the attempt as conflicting, preserving the first report and the first
conflicting digest. A conflict is sticky and contributes unknown usage, never the
sum of contradictory reports. Invalid input and rejected authority do not change
the stored report. This fingerprint is a content digest, not a provider signature.

Only the current execution worker may report, and only during its invocation.
Native scope/intent/running-state checks run inside the write transaction, after
current host authorization outside the transaction. Writes acknowledge after sync.
Activity capture can be disabled, rejected or exhausted independently. Remote
submission, post-completion reporting and corrections use the separate
[host attempt-report command](attempt-reports.md), rather than this worker callback.

## Storage and lifecycle

The existing attempt `activity` record has an optional `measurement` field outside
its rolling `entries` list. The 64-record retention window and 1024-record activity
capture limit never prune this field. It requires no new table, record-layout
change. The current schema-9 store also retains host report revisions and fences
older writers that ignore corrected measurements. Legacy
rows simply have no measurement report. Existing activity updates preserve the
optional field, and queries never backfill reports from old activity.

ETS is ephemeral. Mnesia sync/restart and qualified full backup/restore preserve
the report and conflict marker. Arbitrarily deleting the whole activity row removes
the report too; deleting/archiving attempts changes the retained workflow cohort.
This is not permanent archival or a recovery guarantee beyond the full host backup
contract. No report is automatically imported from legacy financial data.

## Queries and coverage

`Loom.attempt/5` includes effective `measurements` (the latest host override when
present, otherwise the worker report), whose status is `:missing`,
`:reported`, `:unknown`, `:not_applicable` or `:conflict`. Conflicting counter values
are withheld from the public projection. For worker reports, the first report timestamp/digest and
conflicting digest remain available. Host corrections expose their digest, timestamp
and earlier effective values in `attempt_report.history`.

```elixir
Loom.measurements(instance, context, workflow_id,
  [%{name: "input_tokens", unit: "tokens"}],
  attempt_scan_limit: 10_000
)
```

Native `loom_query:measurements/3` applies current workflow read authority and exact
scope. A coherent indexed store read includes **every retained attempt** of that
workflow, including superseded retries, repairs, failed/cancelled and uncertain
work. It is independent of the five recent attempts shown in step snapshots.
Requested names must be unique; name **and unit** must match each report.

Each metric returns:

- `reported_value`: sum of matching available reports, or null without samples.
- `total_value`: sum only when coverage is complete; otherwise null.
- `reported_count`, `not_applicable_count`, `unknown_count`: disjoint attempt counts.
- `pending_count`: queued, running or uncertain attempts, which prevent complete totals.
- `conflict_count`: a subset of unknown attempts; conflicting values are excluded.
- `complete`: no unknown or pending attempts in this retained cohort.

Explicit non-applicability contributes zero to a complete total but is not a
reported sample. An empty cohort has total zero and no reported samples. Counts
describe retained attempts at `as_of_unix_ms`, not future workflow work or an invoice.
The known sum can include a report from an uncertain attempt while its total remains
unknown. Cached/reasoning counts are separate dimensions and are never added to input
or output. No token prices or monetary conversions are inferred.

The native attempt index bounds reads to 1–10000 attempts (default 10000). Exceeding
that bound returns `query_limit_exceeded` without partial totals; sums above the
JSON-safe integer limit return `amount_limit_exceeded`. A concurrent scope/deletion
change produces `workflow_changed`. These are bounded reads, not a latency or peak
memory SLA; activity row size and host policy latency still matter. Fleet/cohort
token aggregation is not included in this slice.

## Codex CLI and deterministic demo

The existing allowlisted Codex terminal counters are published immediately, while
the worker is still active, so a later crash need not lose an already received report.
An identical final adapter submission is idempotent. Activity callback failure no
longer stops numeric parsing. More than one terminal report or turn, withheld
framing, output-limit failure or timeout makes usage unknown; if a report was already
retained, contradictory evidence marks it conflicting. Ambiguous multiple turns are
not summed or deduplicated by token values. A nonzero exit alone preserves an earlier
single terminal report. The [Claude CLI extension](claude-token-reporting.md) now
reports bounded per-model invocation totals through this same contract.
[OpenCode step counters](opencode-token-reporting.md) are available in rolling
activity only: the CLI excludes child-session activity, so complete retained
attempt measurements remain unknown. Other producers stay unknown unless the host supplies the generic measurement
or attempt-report contract.

Loom Code declares its non-agent Git/validation stages and carried-forward approved
work not applicable to **its configured agent token contract**. This does not audit
arbitrary external programs a host might launch from a validation command. Such hosts
need adapters that report all applicable work. This reporting remains unverified.

The dashboard host's manually started local sample records synthetic 123 input,
0 cached input, 7 cache-write input (included in 123) and 11 output tokens, with unknown reasoning usage. Its deterministic
review declares non-applicability. No model service or paid API participates.

## Dashboard and checks

Run detail adds a collapsed **Workflow token usage** section below Approval history.
Expand it to compare reported sums, complete totals and coverage across all retained
attempts. Selecting an operation shows its **Retained token report** above the
rolling model/activity panels. Pause freezes rolling activity only; retained reports
and workflow totals continue to refresh. Step/workspace changes and revoked reads
clear old evidence. The disclosure stays open through live refresh.

Manually start one sample run, select `draft`, wait for the report and expand Workflow
token usage. After draft/review finish, input/output totals are 123/11 and cached
input is 0, with cache-write input 7; reasoning remains Unknown. Reload and reconnect, then select `review`
to see its explicit non-applicability. Older runs remain unknown. Keep recurring
schedules paused; none are needed for these checks.

Native ETS/Mnesia tests cover idempotency, conflict, invalid input, read/write
revocation, scope, overflow, bounded scans, more than five attempts, activity cap
and restart. SDK/component/CLI tests cover zero versus missing, unit mismatches,
early reporting before a failed CLI exit and ambiguous terminal reports. The shared
Code consumer proves unknown custom-agent coverage; five-VM host qualification
preserves exact reports through full backup/restore and abrupt reopen. LiveView and
browser checks cover selection, reconnect, keyboard disclosure and mobile layout.

The manual **Start a sample run** action also demonstrates post-completion host
attribution and correction from 123 to 125 input tokens. See [retained host
attempt reports](attempt-reports.md) for exact semantics, audit bounds and testing.
