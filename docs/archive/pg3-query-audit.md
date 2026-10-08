# PG-3 operational query audit

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../README.md) and
> [current status and roadmap](../internal/roadmap.md). Original evidence and limits remain below.

This slice replaces per-workflow instance-wide scans,
pages startup workflow recovery, enforces the existing schedule read bound in SQL,
and adds a native PostgreSQL parity harness. It does not change dashboard features,
move live data, or start PG-4. The later [phase qualification](pg3-qualification.md)
consolidates the completed audit and final acceptance evidence.

## Implemented reads

| Path | PostgreSQL behavior |
| --- | --- |
| Workflow inspection | Reads attempts only for the selected workflow. More than 10,000 retained attempts returns `query_limit_exceeded`; it never falls back to decoding the whole instance. Normal admitted workflows are below this bound. |
| Retry and continuation | Scoped task/attempt reads with explicit overflow, retaining every selected attempt needed for safety decisions. |
| Repair history and evidence | Scoped attempts before filtering the repair group/task; existing ordinal, generation and receipt checks are unchanged. |
| Interrupted workflow recovery | Reads only that workflow's tasks and attempts before applying the existing conservative suspension logic. |
| Notification task projection | Reads only the selected workflow's tasks. |
| Startup workflow discovery | Keyset pages of 128 active/cancelling workflows, ordered by byte-exact workflow ID. Each page commits its read before starting supervisors. Recovery can change the previous page's statuses without skipping later IDs. |
| Recurring schedule creation, listing and polling | `LIMIT 129` lookahead enforces the existing instance-wide cap of 128; oversized retained data fails explicitly. Current per-schedule authorization and round-robin due selection still operate on the complete bounded set. |

The new private facade methods are `workflow_records/3`, `recovery_page/3` and
`bounded_list/3`. SQL identifiers still come from the fixed record catalogue;
instance/workflow IDs remain parameterized. Non-PostgreSQL backends keep their
existing list-based behavior during the transition. These are not public SDK
query or authorization APIs.

Additive schema **4** creates `workflows_recovery(instance_id, workflow_id)` for
active/cancelling workflows. Existing task and attempt indexes serve scoped reads.
No payloads, IDs, counters or prior migration checksums change. The migration
runner now accepts both the single-statement and multi-statement result shapes
from the pinned driver, while preserving rollback and catalog verification.

## Accounting follow-up

The [accounting slice](pg3-accounting.md) adds schema-5 typed charges/held flags,
indexed correction receipts and paged cost reconstruction. Exact admission totals
are returned by SQL without loading all attempt payloads.

## Pending-work follow-up and remaining audit

The [pending-work slice](pg3-pending-work.md) closes the remaining two identified
whole-instance payload reads: delayed retry discovery now uses the due index and
interrupted reconciliation discovery uses a partial index with keyset pages.
The current core `list`/`list_by` inventory contains only the non-PostgreSQL fallback
below. This closes that inventory; it does not declare all query/failure/payload
qualification complete or establish the later PG-6 performance targets.

`loom_workflow` retains an old list fallback only for Mnesia/ETS/default storage;
the PostgreSQL branch uses the bounded workflow query. The existing creation,
finish-history and attempt cohort queries already have explicit SQL bounds, but
their complete parity/failure matrix is still part of PG-3.

Dedicated follow-ups now cover [authorization outside retries](pg3-authorization.md),
[fresh-VM codec vocabulary](pg3-fresh-vm.md), and [connection outages plus process-level
COMMIT uncertainty](pg3-outages.md). [Single-message payload checks](pg3-payloads.md)
cover accepted submissions/results and rolling activity. The
[final qualification](pg3-qualification.md) resolves accumulated task/receipt/attempt
storage and records the full transaction/error inventory and combined phase evidence.

## Native parity harness

The PostgreSQL engine runner now includes the existing native modules:

- `loom_workflow_tests`
- `loom_capacity_tests`
- `loom_outstanding_control_tests`
- `loom_budget_control_tests`
- `loom_schedule_tests`
- `loom_repair_tests`
- `loom_measurements_tests`
- `loom_executor_view_tests`
- `loom_telemetry_tests`

`loom_pg_test_instance` replaces explicit ETS instance fixtures only while the
PostgreSQL parity suite installs its test-owned pool. It assigns unique instance
IDs so retained rows from an earlier test cannot contaminate a later test. Ordinary
native tests use their original backend; production code has no test toggle.
Mnesia-specific restart/import/crash tests and direct low-level ETS fixtures keep
their original storage. Therefore a green mixed suite does not by itself prove
fresh-VM PostgreSQL recovery or that every native test uses PostgreSQL. The harness
writes `native-coverage.json` with the number of actual PostgreSQL instance starts.

Direct projection fixtures wait for startup recovery readiness before inserting
synthetic active runs; otherwise recovery can legitimately suspend those runs
before the projection assertion. Low-level accounting fixtures now create their workflow/task parents and use
unique task IDs instead of inserting orphan attempts. Capacity fixtures use stable
binary requester labels, with process owners kept only in runtime state. SQL
foreign keys and the codec rejection of PIDs remain unchanged. The 1,024-event
burst correctness fixtures receive explicit PostgreSQL-only waits (80 seconds),
outer test budgets and a three-minute fixture workflow deadline. Memory-backend
waits and production deadlines are unchanged. These adjustments do not change
any fixed PG-6 performance gate or reduce the burst size/retention assertions.

## How to test

From the repository root, with the pinned Docker/PostgreSQL and Erlang/Elixir tools:

```sh
python3 scripts/check_postgres_engine.py --output /tmp/loom-pg3-scoped-check
```

Use a fresh output directory. The runner creates/removes only its own disposable
databases. It checks schema upgrades, scoped-read isolation, explicit overflow,
paged recovery, index eligibility, ownership/failure cases, native parity and the
SDK. It never contacts the live preview or a model provider.

Store tests place invalid payloads in an unrelated workflow to prove selected
reads do not deserialize unrelated rows. A 10,001-attempt workflow proves the
explicit overflow boundary. Recovery tests include binary IDs, terminal states,
page-boundary status changes and cursor exhaustion. `EXPLAIN (ANALYZE, BUFFERS)`
with sequential scans disabled checks index eligibility; it is not a measured
retained-history capacity or throughput claim.

## Retained development evidence

The first run (`/tmp/loom-pg3-reads-1`) exposed the migration driver's
single-statement result shape. The second (`/tmp/loom-pg3-reads-2`) passed the
foundation/store/engine checks but failed 9 of 174 native tests: legacy orphan
fixtures, PID requester fixtures and memory-oriented burst waits. Its harness
recorded 165 PostgreSQL instance starts. The third (`/tmp/loom-pg3-reads-3`) passed
173 of 174 native tests and exposed the direct projection fixture/startup race.
These failed runs remain available as diagnostic evidence, not qualification.

## Database qualification

`/tmp/loom-pg3-reads-4/report.json` passed on base revision `8e2925e` and source
SHA-256 `8980292b6525a40ef557ea0ec92477f4aa8d0f70205b89735fde067e6c6d22c7`.
Foundation, store and engine stages passed, including the 1→2→3→4 upgrade and
one intentionally lost COMMIT reply. All **174 native tests** passed (229.61
seconds including runner overhead); `native-coverage.json` records **166
PostgreSQL instance starts**. All **39 SDK tests** also passed. Explicit
Mnesia/direct ETS cases in those suites retain their original backends. The
disposable database project was removed successfully.

The identical source also passed all **29** existing release stages in
`/tmp/loom-pg3-scoped-release/report.json`: **571 suite tests**, two fresh consumer
tests, recovery/restore, packaging/releases and browser validation (87.17 seconds).
This regression uses the established Mnesia/ETS host profile; it does not qualify
a PostgreSQL dashboard cutover. `/tmp/loom-pg3-scoped-results.json` joins both
passing reports. Python syntax, changed Markdown links and diff checks passed.
