# D5 qualification

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../README.md) and
> [current status and roadmap](../internal/roadmap.md). Original evidence and limits remain below.

Status: **D5 complete for the bounded single-owner profile**, 2026-09-21.
Bulk cancellation/retry, runtime worker/admission/budget controls and recurring UTC
schedules are implemented through the native engine, SDK and opt-in dashboard.
The closing audit found no remaining acceptance gap within this profile. It corrected
outdated delivery statements and made recurring-schedule restore precautions explicit.

## Candidate and evidence

Qualified implementation: `63f47737fd10977002d326d2e60c3abceb2fcf63`.
The combined run began on base `8ceb514` with the changes that became this commit.
The audit verified that the committed non-Markdown source still has the exact
fingerprint recorded before and after that run:

```text
4a846bb116b3cb598d4d5265d7d14bad8b80ed38728e32b7f9c0c603114bfc11
```

Evidence: `/tmp/loom-d5-schedules-dashboard-qualified/report.json`, retained logs
and desktop/mobile screenshots. **All 27 stages passed**, with **470 suite tests**:
native 241, SDK 36, Loom Code 30, dashboard 33, remote host 11, dashboard host 118
and separate retention profile 1. Two independent package-consumer tests also passed.
The stages cover architecture, formatting, fresh xref, crash/restart, backup/restore,
retry, delayed retry, repair, recurring schedules, remote recovery, package consumers,
production release and Chromium. Browser version 151.0.7922.34 completed in 82.32 s.
Architecture is 61 engine / 12 product modules; xref reports 150 unused exports and
no undefined calls. Tests use disposable local data and deterministic operations.
No provider account or paid LLM call is required.

Closure changes are documentation-only. Existing passing checks were not rerun:
the source fingerprint and all 27 recorded stage outcomes were verified against the
committed implementation. Changed-document relative links and whitespace are checked
separately. This record does not upgrade D4's earlier workload measurements into a
performance claim for D5 mutation traffic or schedule discovery.

## Acceptance map

| Acceptance area | Behavior and evidence |
| --- | --- |
| Bulk replay cannot multiply effects | At most 20 exact reviewed targets; immutable actor/scope/operation binding, stable child IDs, per-item receipts and explicit pending continuation. `loom_workflow_tests` covers concurrent callers and both cancellation/retry receipt gaps, including three-VM abrupt reopen/full restore. Accepted retry replay never reactivates work. |
| Filters cannot retarget a confirmed batch | Server-owned workflow revisions and exact retry step/attempt identities remain frozen across pages and filters. Host `bulk_test.exs` covers injected targets, stale mixed outcomes, revocation, passive reconnect and continuation; Chromium checks keyboard/mobile previews and receipts. |
| Runtime changes have explicit admission semantics | Worker, outstanding and budget controls have independent revisions, native management/observation permissions and durable creator/scoped receipts. `loom_capacity_tests`, `loom_outstanding_control_tests` and `loom_budget_control_tests` cover concurrent changes, admission ordering, caller loss and three-VM restart/full restore. Matching SDK/host suites exercise actual work. |
| Schedule restart retains occurrence identity | One local recovery owner atomically saves cursor and intent before submission. `loom_schedule_tests` and the four-VM `check_host_recurring_schedule.py` fixture stop before submission and after workflow creation but before acknowledgement. Recovery observes an existing workflow without resubmitting or restarting it. |
| Time and execution identity are explicit | Fixed UTC intervals, immutable definition/input/timing, bounded skip/coalesce, pause/resume and manual triggers. Automatic occurrences use the creator with fresh authority; manual occurrences use the triggering actor. Native/SDK tests cover independent submission permission, stale revisions, clock boundaries and missed slots. |
| Dashboard reads never dispatch commands | Optional host callbacks, exact confirmation, fresh worker authorization, single-flight requests and passive actor-scoped receipt URLs. Fifteen schedule host tests plus existing bulk/limit tests cover caller loss, workspace changes, privacy and pagination. Chromium creates paused, triggers one manual occurrence, resumes one automatic occurrence, pauses, then reloads historical receipts without additional work. |
| Upgrade and lifecycle boundaries are retained | Schema 8 fences older writers; schema-4/5/6/7 migration retains pre-migration backups and earlier records. `loom_store_generic_tests` and the control-specific restore fixtures cover settings, receipts and accounting. Full restore returns to the backup recovery point; post-backup acknowledgements can be lost. |

The canonical contracts are [bulk cancellation](design/bulk-cancellation.md),
[bulk retry](design/bulk-retry.md), [worker capacity](design/runtime-capacity.md),
[outstanding admission](design/runtime-outstanding-capacity.md),
[budget administration](design/runtime-budget.md) and
[recurring schedules](design/recurring-schedules.md).

## Operating limits and lifecycle

- **Ownership:** one active local owner per instance. Mnesia is durable; complete
  ETS instance loss is ephemeral. No distributed leases, failover fencing or mixed
  binary deployment qualification is implied.
- **Bulk:** 1–20 targets per command, no all-or-nothing transaction across workflows.
  A one-second budget is checked between items; an in-flight native call can exceed
  it. Pending continuation is explicit. Reads and startup do not continue batches.
- **Workers:** finite 0–1024 local slots; zero pauses new local starts and lets
  existing work finish. There is no Unlimited worker setting or remote fleet resize.
- **Admission:** finite 0–1,000,000 outstanding operations or explicit Unlimited.
  Zero closes new operation admission. Existing reservations are preserved; an
  unresolved remote operation can continue to hold one after its local worker exits.
- **Budget:** cumulative integer 0–9,007,199,254,740,991 microunits or Disabled.
  Zero can still admit free work when prior charges/reservations are zero. Disabled
  creates no new budget reservations and skips workflow/instance budget admission;
  retained charges and reservations remain. Re-enabling never invents missing usage
  or resets spend. Changing the accounting mode can block continuation until the
  workflow's original mode is restored.
- **Schedules:** at most 128 retained schedules per instance across scopes; at most
  16 processed per discovery pass, approximately once per second. Intervals range
  from one second to 365 days, with UTC-only skip/coalesce behavior. These are bounds,
  not a measured throughput or exact-time delivery guarantee. Runs may overlap.
- **Delivery:** at most one workflow identity per occurrence in the intact local
  store. Accepted receipts do not promise successful execution or exactly-once
  external effects. Conservative workflow recovery can require explicit continuation.
- **Retention:** batch/administration receipts, schedule templates and occurrence
  history have no expiry/deletion API. Event retention does not prune them. The
  per-record/page/catalog bounds do not bound total retained database size.
- **Restore:** full, quiescent backup with matching host receipts and external-effect
  reconciliation. Restore reinstates persisted limits, accounting, templates, cursors
  and receipts at its recovery point. Boot defaults do not replace saved settings.
  Pause automatic schedules and resolve claimed work before backup; hold automatic
  and manual schedule authority closed while validating restore. Pausing alone does
  not stop an already claimed occurrence. See the [host procedure](design/backup-restore.md#host-procedure).

Deferred profiles remain explicit: cron/local calendars/DST, mutable templates,
schedule deletion, receipt/history archival and expiry, batch-history catalog UI,
priority/weighted tenant fairness and rate limiting, periodic budget replenishment,
legacy accounting backfill, distributed scheduling and broader throughput/soak
qualification. These require separate contracts and evidence; they are not hidden
requirements for this closed bounded milestone. Existing D3/D4 recovery and workload
limits remain in force.

## Reproduce and inspect

From the repository root, use a new output directory:

```sh
CHROMIUM_PATH=/path/to/chrome \
python3 scripts/check_d3_release.py --output /tmp/loom-d5-release-check
```

The runner retains its historical D3 filename but includes all 27 current stages,
including D5 native/SDK/host suites, bulk/control VM recovery and schedule/browser
checks. It writes `report.json`, logs and screenshots. For schedule crash boundaries
alone, run `python3 scripts/check_host_recurring_schedule.py`. See
[Testing](../internal/testing.md) for dependencies and focused commands.

In the [demo host](../../examples/dashboard_host/README.md), open `/loom/schedules`:
create a paused **Demo draft · local fixture**, close its receipt, then **Trigger now**
and confirm with a reason. Inspect the accepted occurrence and **View run**. Reload
its receipt URL: no new occurrence should appear. Resume to permit automatic slots,
then pause when finished. On Runs, verify bulk previews retain targets across filters
and that historical worker/admission/budget receipts remain distinct from current
settings. The automated browser flow tests mutations in its own disposable database.

## Next checkpoint

**D6 — agent operations and product extensions.** Start with host-owned artifact and
evaluation inspection for an exact workflow/step/attempt: a bounded extension contract,
fresh native and product authorization, and a Loom Code diff/check/candidate view
alongside a non-coding fixture using the same dashboard contract. Existing generic
attempt evidence, artifact links, usage accounting and decision receipts are foundations;
D6 must keep product rendering and policy outside the generic engine. Rich model/tool
activity and provider-specific usage breakdowns remain D6 work, with missing usage
reported as unknown.
