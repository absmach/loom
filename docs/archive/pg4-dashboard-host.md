# PG-4: PostgreSQL dashboard host integration

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../README.md) and
> [current status and roadmap](../internal/roadmap.md). Original evidence and limits remain below.

**Status:** dashboard PostgreSQL integration implemented and qualified. The remote host is already
qualified; the [embedded host and consumers](pg4-embedded-host.md) now complete PG-4.
Existing Mnesia
configuration and live data remain unchanged pending offline migration and cutover.

## Host storage boundary

`LOOM_STORAGE=postgres` selects explicit runtime connection configuration. A supervised
host pool opens only after Loom schema validation and checks the host business tables.
The workflow instance and host effects share the database. Dependent services shut
down before the pool. Pool or instance ownership loss stops the host and requires explicit
application restart; workflow recovery keeps its normal suspended-work rules. Sandbox remains
an explicitly configured ETS instance.

The host migration creates bounded bytea rows for drafts and original submission
acknowledgements. The existing native codec preserves binary values, atom keys and
NULs. `Loom.Effects.complete/3` supplies the transaction for each draft write; a SQL
error or invalid output rolls back both draft and completion receipt. Cancellation
uses the same receipt lock and cannot be overwritten by late completion.

Submission acknowledgement is separate from final outcome evidence. A single SQL
upsert preserves the first result, returns it on same-envelope replay, and rejects
a changed binding. Completion never replaces the original acknowledgement. Read or
write failures yield missing/uncertain evidence rather than invented success.
The fixture's remote worker is still a local task, not an external transport.

## Qualification

```sh
python3 scripts/check_postgres_dashboard.py --output /tmp/loom-dashboard-postgres-check
```

The runner uses fresh databases on one disposable primary and checks:

- Missing host schema rejects startup without creating tables or falling back.
- Runtime credentials cannot create tables; application stop/reopen cleans up the
  pool and preserves drafts, acknowledgements and receipts. Injected pool loss and
  native ownership-process death shut down the host without automatic reacquisition.
- The full dashboard host test suite, including budget controls, with its main
  workflow instance on PostgreSQL; a separate retention run pins a small event window.
  Deliberately ephemeral test instances and Sandbox remain ETS.
- Business write rejection, invalid-output rollback, NUL round-trip, concurrent
  acknowledgement replay, stale binding rejection and completion/cancellation races.
- Four-VM effect/budget/continuation recovery and three-VM fixtures for explicit retry,
  scheduled retry and bounded repair. Each asserts Mnesia is stopped on SQL startup.
- A production release assembled and booted with PostgreSQL and Mnesia stopped.
- Existing browser checks against a fresh PostgreSQL host, with retained screenshots.
  Full navigation waits for LiveView to connect before sending interactions; the
  cancellation fixture reviews a stable approval-gate run. Revision checks remain
  enforced. Crash fixtures refresh only commands explicitly refused as stale.

The release runner includes this gate alongside its staged legacy checks. Existing
Mnesia backup/restore and recurring-restore fixtures are preserved, not claimed as
PostgreSQL restore evidence. Full SQL release/package/restore/performance qualification
remains PG-6. The default host configuration changes during the scheduled transition;
this checkpoint adds no online migration or fallback.

## Evidence

Final candidate run: `/tmp/loom-pg4-dashboard-10/report.json`, source digest
`6264aaf62721c5846cb2a491dd374a1a733f108134381aacb2339998ccbdc3b0`.
Passed 2026-09-24 on unchanged source: foundation (4), dashboard host tests (138),
separate retention tests (2), lifecycle/fail-stop checks, four recovery scenarios
(13 VM boots, nine abrupt exits), production release boot, all 42 browser checks,
and container/volume cleanup. The final host suite took 177 seconds and browser
qualification took 128 seconds. These are fixture timings, not workload benchmarks.

The staged legacy suite passed 137 tests, and all four Mnesia recovery scenarios
passed during this checkpoint. Logs are in `/tmp/loom-pg4-dashboard-legacy.log` and
`/tmp/loom-pg4-dashboard-legacy-{effect_recovery,retry,scheduled_retry,repair}.log`.

The browser used installed Chromium 151.0.7922.34 via `CHROMIUM_PATH`; the runner
respects that setting when the Playwright package's expected browser is absent.
The host suite defaults to four BEAM schedulers unless `ERL_FLAGS` is supplied.
This is functional evidence, not PostgreSQL workload/performance or restore
qualification. The latter remains PG-6, along with fresh external consumers and the
full PostgreSQL release gate.
