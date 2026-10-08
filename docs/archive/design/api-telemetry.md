# Opt-in API telemetry

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

D4's eighth slice supplies local API counters and latency histograms, a separately
authorized SDK query, dashboard inspection and a host-owned Prometheus scrape
example. It measures public API replies; durable workflow outcomes, finish-time
history and usage accounting remain separate sources of truth. This is a telemetry
foundation, not distributed tracing or provider/executor lifecycle instrumentation.

[ADR 0008](../../internal/decisions/0008-optional-opentelemetry-tracing.md) records the accepted
direction for optional OpenTelemetry tracing alongside these metrics. Tracing,
context propagation and OTLP export are not implemented by this API; the separate
slice will qualify them before broader remote-executor deployment support.

## Enable and read

```elixir
{Loom,
 id: "product-workflows",
 telemetry: true,
 authorization: %{module: Product.Policy, options: %{}}}

Loom.telemetry(instance, context)
```

The native option `telemetry` is a boolean and defaults to false. Enabling it creates
one ETS table owned by the instance supervisor. No callback, exporter, network
connection, timer, extra supervised service or metrics dependency is added. The
native read is `loom_query:telemetry/3`, with `%{schema_version: 1}` as query; no
workflow IDs, scopes or filters are accepted in that query object. Context remains
the host-built native context, validated as on other APIs.

The separate current `observe_telemetry` policy receives `%{instance_id: id}` as
resource and is checked before and after collection. This permission authorizes
**instance-wide observations from all scopes**, including rejected calls. Normal
workflow list/read permissions do not grant it. Hosts must reserve this permission
for an appropriate administrative identity; it is not an own-tenant metric view.
Telemetry configuration enables collection, never read authority. Local code in
the same BEAM remains trusted, as with the rest of the embedded engine.

Available results contain `schema_version`, `status: available`,
`started_at_unix_ms`, `as_of_unix_ms`, and 20 fixed `series` rows. Disabled telemetry
returns `status: not_configured`; missing observation state returns `unavailable`;
overflow returns `counter_limit_exceeded`. These states have null startup time and
no series, never a fabricated array of zero counters. Denied reads return the
normal native `forbidden` error. Invalid envelopes return `invalid_input`.

## Measurement semantics

The fixed operation labels are:

- Control: submit, decide_gate, cancel, reconcile, cancel_effect, resume, retry,
  schedule_retry, cancel_retry, correct_usage.
- Query: get, attempt, activity, spans, child_runs, events, list, aggregate, history, executors.

The span and child-run queries each add one fixed query series. D5 bulk cancellation adds no series: each dispatched single-run cancel
is instrumented normally. Batch command envelopes and batch-result reads do not
add series, and API counts do not represent the number of completed batches.

Each row contains `category`, `operation`, `count`, `ok_count`, `error_count`,
`exception_count`, `duration_sum_us`, `mean_duration_us`, and `duration_buckets`.
No workflow, task, attempt, actor, tenant, host operation registry name, payload,
receipt, command reason, error code/text, stack trace or instance ID becomes a label.

Measurement begins after native context/envelope validation and instance option
resolution. It includes current authorization, service queueing and the API's read
or command handling, ending when the native body returns or raises. It excludes
SDK encoding, HTTP transport and metrics recording overhead. Durations use the
monotonic clock in integer microseconds; startup/read timestamps use wall time.
Wall-clock changes therefore do not produce negative measured durations.

`ok_count` means the native body returned an `ok` envelope, including an optional
projection whose own status is unavailable. `error_count` counts returned error
envelopes; `exception_count` counts caught error/exit/throw signals, preserving the
original class, reason and stack. This is not HTTP status classification. A command
accepted for reconciliation/cancellation can return OK long before its work settles.
Exact command replays count as API calls without implying another durable transition.

Invalid envelopes and calls that fail before metrics configuration is resolved are
excluded. In-flight work is not counted until it returns/raises. Untrappable caller
termination, VM exit, missing table or loss between command completion and observation
can omit a measurement. Telemetry reads, scrapes and internal lifecycle transitions
are not instrumented, so scrapes do not count themselves. Regular dashboard polling
of instrumented APIs does contribute to counters. These best-effort observations
must never be used as billing or exactly-once completion evidence.

Histogram upper bounds are 100, 500, 1,000, 5,000, 10,000, 50,000, 100,000, 500,000,
1,000,000 and 5,000,000 microseconds, followed by `infinity` (a string in JSON).
Bounds are inclusive. Public buckets are cumulative; the final bucket equals
`count`. The mean rounds down to whole microseconds and is null with zero samples.
There are no invented percentiles or rates; consumers can compute interval rates
and approximate histogram quantiles using successive observations.

## Isolation, bounds and lifetime

The table preallocates 20 rows. One atomic `ets:update_counter` updates the call's
count, outcome, duration sum and one disjoint internal bucket. A public row is
therefore internally consistent even during concurrent writes. Rows are read
independently; the complete response is not one globally atomic fleet snapshot.
No storage transaction or workflow-owner callback writes metrics. There is no
per-call process/mailbox allocation or history list. Metrics recording failure is
caught and cannot change the original API return or exception.

Cells saturate at a sentinel above the maximum safe JSON integer
9,007,199,254,740,991, which makes subsequent reads unavailable without exposing
wrapped or truncated samples. No further integer growth occurs. Startup tables
remain fixed in key count regardless of workflow identifiers or request volume.
The host can start a fresh instance supervisor to begin a new telemetry epoch;
there is no dashboard reset command that silently resets counters.

A full instance-supervisor restart or VM restart resets telemetry. Restarting a
child within the same supervisor retains the table and startup time. Metrics are
not stored in Mnesia, included in backups, imported, reconstructed from events or
restored with workflow state. A restored database begins a fresh telemetry epoch,
while its durable charges and receipts survive. No schema migration is introduced;
the store remains schema 4. Loss/reset of telemetry never replenishes capacity or
budgets, and cannot change command idempotency.

## Prometheus exposition

```elixir
case Loom.Telemetry.prometheus(instance, current_context) do
  {:ok, body} ->
    conn
    |> put_resp_header("content-type", Loom.Telemetry.content_type())
    |> put_resp_header("cache-control", "private, no-store")
    |> send_resp(200, body)
  {:error, _} -> send_resp(conn, 503, "Telemetry unavailable")
end
```

Every invocation rechecks native authority. Nonavailable or denied observations
return an error with no samples. A response describes one instance; hosts should
use distinct scrape targets or trusted target labels for multiple instances instead
of concatenating indistinguishable series. Hosts own identity, authorization, TLS,
scrape scheduling, storage, queries and alerting.

The formatter follows the [Prometheus text 0.0.4 exposition contract](https://prometheus.io/docs/instrumenting/exposition_formats/)
(reviewed 2026-09-19): grouped HELP/TYPE definitions, unique sample labels, cumulative
histogram buckets with a matching `+Inf` count, seconds as the duration unit, and
a final newline. It emits `loom_api_requests_total` with category/operation/outcome,
`loom_api_duration_seconds` with category/operation, and the
`loom_telemetry_started_at_seconds` gauge. Integer-to-decimal conversion preserves
microsecond precision without converting counters through floating-point arithmetic.
This is 321 samples in three metric families; it does not claim OpenMetrics or OTLP
support. No Prometheus server is required to use Loom.

The local dashboard host exposes `/demo/metrics`. Like its other demo routes it
uses the loopback-only fixture session; production hosts must supply real scrape
identity and policy. The controller resolves the current session, ignores query
parameters as authority, checks native permission and returns `private, no-store`.
Its separate pipeline accepts Prometheus's text Accept header. It is an example
route, not a public endpoint automatically mounted by the dashboard package.

## Dashboard and qualification

Runs adds **API telemetry**, explicitly labelled Entire instance / Since startup,
with read/reset timestamps and a keyboard-accessible expandable table. The table
shows counts, OK/error/exception coverage and mean API latency. Disclosure state
survives live refreshes, and the table scrolls on mobile. Workflow filters and the
creation interval do not affect instance counters. Denial/unavailability clears
previous metrics while preserving authorized run data; dashboard read revocation
clears the whole view.

Native tests exercise all 18 facades, failures, context/query validation, separate
and revoked telemetry authority, global-scope semantics, exception preservation,
missing state, overflow saturation, owner reset, cardinality and concurrent row
consistency. SDK tests count real submission/replay without duplicating workflows
and exercise authorized export. The full Mnesia restore fixture now asserts fresh
zero metrics after both restore and subsequent abrupt restart, while checking
retained workflow charges/receipts. Host/browser tests exercise refresh/reconnect,
revocation, scrape headers/identity and keyboard/mobile disclosure behavior.

## Local measurement — 2026-09-19

From `packages/loom_dashboard`:

```sh
MIX_ENV=test mix run ../../scripts/check_dashboard_telemetry.exs
```

The fixture compares enabled/disabled telemetry over empty-store public list reads,
with 1,000 timed serial calls then 8,000 calls from 16 concurrent callers. Enabled
telemetry records exactly 9,001 calls including one warmup. It also measures 1,000
metric reads, 100 component renders and 100 authorized expositions. No worker,
provider, real host policy, large dataset, network exporter or preview store is used.

| Store | Telemetry | Serial list p50 / p95 | 8,000 concurrent calls elapsed | Telemetry read p95 | Table bytes before / after |
| --- | --- | ---: | ---: | ---: | ---: |
| ETS | off | 23 / 47 µs | 242.44 ms | 12 µs | 0 / 0 |
| ETS | on | 34 / 58 µs | 279.83 ms | 35 µs | 15,200 / 15,200 |
| Mnesia | off | 41 / 63 µs | 142.23 ms | 10 µs | 0 / 0 |
| Mnesia | on | 33 / 46 µs | 131.28 ms | 28 µs | 15,200 / 15,200 |

Enabled read responses were 8,481 bytes. Enabled component-render p95 was 221 µs
(ETS fixture) / 57 µs (Mnesia fixture); exposition p95 was 558 / 294 µs. Results
vary with warmup/scheduling; the faster enabled Mnesia sample is not a speedup claim.
Table memory excludes caller heaps and the workflow store. This narrow concurrent
counter/read experiment does not close D4's representative viewer/executor scale
qualification. Evidence: `/tmp/loom-d4-telemetry-benchmark.json` and `.log`.

The generated exposition was independently parsed by `prometheus-client` 0.26.0
(installed only under `/tmp`), checking all three families, 289 unique samples,
18 cumulative histograms and their matching final counts. Evidence:
`/tmp/loom-d4-telemetry.prom` and `/tmp/loom-d4-telemetry-parser.json`.

Native/SDK bulk retry follows the same rule as bulk cancellation: each dispatched
`retry` call uses its existing API series, while the batch envelope/result query
adds no series. See [bulk retries](bulk-retry.md).
