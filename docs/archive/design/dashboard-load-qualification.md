# Concurrent dashboard and executor qualification

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

D4 measures an embedded, single-VM host with one local Mnesia instance, deterministic
local executors and real Chromium LiveView sessions. This complements the earlier
100/1,000/5,000-record isolated aggregate/index benchmarks. It is not a distributed
fleet capacity claim or a long-duration soak test.

## Reproduce

Build dashboard assets normally, then run from the repository root:

```sh
CHROMIUM_PATH=/path/to/chrome \
python3 scripts/check_dashboard_load.py --output /tmp/loom-dashboard-load
```

The output directory must be new. Default profiles are `100:1,1000:0,1000:8`
(primary retained runs : browser viewers). `--profiles` allows a smaller diagnostic
run, for example `100:1`; profiles outside the recorded matrix are unqualified.
Each profile starts a fresh loopback-only host and temporary Mnesia directory.
It never contacts existing previews, model providers or external receivers.
The runner tears down host/browser processes and deletes disposable storage on
success or failure, while retaining JSON evidence, logs and a dashboard screenshot.
A source fingerprint prevents combining measurements from changing code.

Seed history uses public SDK submissions and actual completed operations, not
synthetic store writes. Each primary run has one completed operation. Another 10%
of that number lives in a separate Review resource and must not enter Studio's
counts or rows. Two additional workflows wait at approval gates; authorized fixture
decisions complete them during measurement. The four-worker instance enables
telemetry and a 1,000,000-microunit budget. Operations reserve and verify zero units,
so budgets/usage/reservations participate without introducing paid effects.

The measured producer offers 80 one-operation workflows at four per second; each
operation waits 750 ms. At most eight submissions/completion polls are in flight.
Offered-start lag is measured against the original schedule, so slowing down the
producer cannot silently turn overload into a passing fixed-rate claim. Four
additional SDK reader loops each request full list/execution/usage projections and
24-hour finish history, then wait one second. Their recorded request count shows
the actual completed rate, including slow reads. The producer must finish every
workflow, and final totals/zero verified usage must match exact expected values.

At eight viewers, six browser tabs display Runs and two display watched run details.
All use the real dashboard's refresh/subscription behavior. Five search interactions
run in one list tab while work executes. A future upper UTC boundary deliberately
includes new workflows in the fixed creation cohort. The single-viewer case uses
one Runs tab; the zero-viewer reference still has four SDK readers and producers,
so it is not an unloaded execution benchmark. Browser contexts close before the
final memory sample, and all observed connected LiveView processes must stop.

## Measurements and gates

Gates were set before running the workload:

| Check | Required bound |
| --- | --- |
| Full list/execution/usage and history query p95 | Each below 2,000 ms |
| Workflow completion p95 (includes the 750 ms fixture wait and polling) | Below 5,000 ms |
| Maximum offered-start lag | Below 2,000 ms |
| Search-to-visible-results p95 (includes 250 ms debounce) | Below 3,000 ms |
| Connected server render/diff p95 | Below 500 ms |
| Longest observed browser patch gap | Below 10,000 ms; at least eight patches per viewer |
| Sampled total BEAM memory | Below 1 GiB |
| Sampled individual LiveView memory | Below 32 MiB |
| Sampled LiveView mailbox | Fewer than 100 messages |
| Completion, scoped totals, browser errors and viewer cleanup | Exact checks; no errors or remaining viewers |

SDK timings use monotonic elapsed time around actual calls. Phoenix telemetry
measures connected render/diff and `handle_params` duration; static HTTP renders
are excluded from connected-viewer metrics. Browser timing measures initial usable
connections and filter-to-visible-row latency. Patch gaps include normal refreshes,
subscriptions and interactions; they are not a pure scheduler latency metric.
Per-tab JavaScript heap comes from Chromium's performance metrics.

One-second server samples record total BEAM memory, process counts, connected
viewer memory/mailboxes, resident Mnesia table bytes/rows and current database file
sizes. These are sampled observations, not allocator/RSS peaks, browser process RSS
or the maximum transient heap between samples. File sizes can change with Mnesia
log rotation; retained disk size is not write amplification. Instrumentation itself
adds a small ETS sample buffer. Empty, seeded, connected, completed and closed
snapshots distinguish history growth from viewer lifetime. Ordinary host runtime
performs memory reclamation; the harness does not force garbage collection during
qualification.

## Problems found and fixed

The first 100-run experiment showed excessive retained temporary heaps in idle
workflow schedulers/coordinators/tasks. The native processes now hibernate after
one idle second, compacting those heaps while preserving process identities,
monitors, timers, workflow state and command wake-up. This does not archive runs,
remove receipts or retire terminal supervisors. Per-workflow runtime structures
and durable history still grow with retained workflows; unbounded retention is not
a bounded-memory promise. Native tests check waking a hibernating waiting gate,
completing it and replaying the same receipt after it becomes idle again.

The 1,000-run reference also exposed contention from exclusive record locks in
query snapshot ownership checks. The internal `read_transaction/2` store callback
now permits shared Mnesia read locks for query snapshots. Write transactions retain
their original exclusive reads and sync-log barrier; a nested read inherits its
enclosing transaction. Mnesia rejects store mutations within an outer read snapshot
and cleans the read mode after return, exceptions and retries. ETS keeps its
existing instance transaction lock. Native tests hold two simultaneous read
snapshots, prove a writer waits until both finish, reject snapshot mutation, and
verify the next write/nested write transaction still works. Bulk creation,
execution and finish snapshots also take one shared scoped-record table lock before
traversing indexes, avoiding thousands of individual lock-server requests. This
blocks record writers across physical-table namespaces for the snapshot duration;
it does not establish per-instance lock isolation. No schema change.

Individual workflow polling also repeatedly scanned all instance executions and
tasks, including once per retry candidate. Snapshots now use the existing workflow
execution index and exact task IDs, then reuse those records for continuation and
retry projections. Authoritative command checks still read their own current
records. Legacy default stores and oversized histories retain the full-scan
fallback; evidence is never silently truncated.

Detail refreshes and subscriptions also copied every event in the instance before
filtering. The Mnesia event read now applies scope/workflow selection inside the
table engine and only returns matching payloads. This preserves transactional
visibility, ordering and staged writes, covered by a scoped event-selection test.
It remains a table scan, not a new durable index or archival policy.

## Evidence and supported envelope

The complete matrix passed on 2026-09-19, recorded in
`/tmp/loom-d4-load-qualified/report.json`, against base revision `ce89316` and source
fingerprint `317652c279499b190d4de0481276711f91280c48891f7c956eebbb2be0ecbc56`.
Environment: Linux 7.1.9, Intel Core Ultra 9 185H, 22 logical CPUs, Elixir 1.20.2 /
OTP 29, Chromium 151.0.7922.34. Browser and host share this development machine.
No other qualification/build suite ran concurrently with the final load matrix.

| Primary seed / viewers | List p95 | History p95 | Completion p95 | Search p95 | Render p95 | Maximum offered lag |
| --- | --- | --- | --- | --- | --- | --- |
| 100 / 1 | 28.5 ms | 5.8 ms | 829 ms | 349 ms | 2.3 ms | 1 ms |
| 1,000 / 0 | 190.7 ms | 37.6 ms | 1,062 ms | — | — | 3 ms |
| 1,000 / 8 | 200.8 ms | 29.5 ms | 1,475 ms | 542 ms | 5.0 ms | 3 ms |

All profiles completed 80 offered workflows, preserved exact scope/usage totals,
reported no browser exceptions and released every connected viewer. Reader loops
completed 80/72/72 list/history pairs respectively. The eight-viewer maximum patch
gap was 1,164 ms. Sampled viewer mailboxes were empty; the largest sampled viewer
heap/process allocation was 25.4 MiB, and the largest sampled browser JS heap was
5.0 MiB. Search percentiles cover five interactions per browser profile; they are
small-sample qualification observations, not a production distribution estimate.

| Primary seed / viewers | Sampled active VM peak | VM after viewer close | Resident store after load | Database files after load |
| --- | --- | --- | --- | --- |
| 100 / 1 | 174.0 MiB | 100.3 MiB | 2.68 MiB | 4.91 MiB |
| 1,000 / 0 | 412.0 MiB | 178.1 MiB | 16.23 MiB | 13.43 MiB |
| 1,000 / 8 | 509.7 MiB | 183.4 MiB | 16.22 MiB | 13.32 MiB |

The empty eight-viewer host used 71.8 MiB. Its resident tables grew from 15.12 MiB
after seed to 16.22 MiB after the workload; files grew from 11.28 to 13.32 MiB.
The 100-run profile's post-seed VM snapshot was 298.8 MiB, above its later active
peak, so the active-sample column is not a peak over startup/seeding. Raw evidence
includes every phase separately. Terminal runtime and durable history remain
retained after browsers close. The same-source combined release result is recorded
in the [D4 closure record](../d4-qualification.md) and validation history.

This profile excludes slow/network-backed authorization policies, large payloads,
large graphs, highly contended nonzero budgets, remote executor transport, multiple
Mnesia nodes, many host instances, durable archival and long-running retention
soaks. Earlier isolated 5,000-run projections do not qualify 5,000 concurrently
executing workflows or extrapolate this viewer count. Production deployments must
measure their own host policy, payload, graph, storage and workload distribution.
