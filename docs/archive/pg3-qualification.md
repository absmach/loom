# PG-3 engine and SDK qualification

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../README.md) and
> [current status and roadmap](../internal/roadmap.md). Original evidence and limits remain below.

**Status:** PG-3 is complete and qualified. PG-4 host effects/outbox helpers are
next. This document is the consolidated PG-3 acceptance record; earlier slice
documents retain their development evidence.

## Acceptance map

| PG-3 requirement | Implementation and evidence |
| --- | --- |
| Explicit engine and SDK PostgreSQL configuration | Host-owned pool, explicit instance identity, schema verification, no implicit database or ephemeral fallback; engine and SDK suites. |
| Native workflow and command parity | Nine native modules cover workflows, gates, cancellation, retry/reconciliation, bulk, repair, budgets, outstanding/local capacity, recurring schedules, reports/measurements, executor inventory and telemetry. The harness records actual SQL instance starts. |
| Identity, receipts, cursors and totals | Shared store fixtures, native replay/conflict/revision/authorization cases, scoped range/finish/attempt queries, correction receipt indexes, SQL charge/held aggregates, paged cost reconstruction. |
| Bounded operational discovery | Indexed due retries, paged pending reconciliation and active-workflow recovery; scoped task/attempt reads; explicit cohort overflow. See the query/accounting/pending-work audits. |
| Accepted payloads and accumulated evidence | Public maximum byte/node/depth fixtures; complete rolling activity; schema 7 collection storage; exact task and attempt results, command receipts, rollback, restart and inline compatibility. |
| Atomicity and callback safety | Transaction inventory below; parent, children, indexes, receipt, event and counter writes share one fenced transaction. Policy/executor/notification callbacks remain outside retry loops. |
| Restart and uncertainty | Dedicated cold-VM recovery; ownership epoch/session fencing; real connection outage; one lost SQL COMMIT acknowledgement; three confirmed engine COMMIT replies withheld across service death, caller death and timeout. |
| Combined regression | Full PostgreSQL runner plus the established 29-stage release runner on the same source digest. The latter retains its Mnesia/ETS host profile. |

The nine native modules are `loom_workflow_tests`, `loom_capacity_tests`,
`loom_outstanding_control_tests`, `loom_budget_control_tests`, `loom_schedule_tests`,
`loom_repair_tests`, `loom_measurements_tests`, `loom_executor_view_tests`, and
`loom_telemetry_tests`. Explicit Mnesia crash/import tests and direct ETS projection
fixtures retain those stores; a mixed suite count is not a claim that every test
uses SQL. Separate PostgreSQL fault and fresh-VM stages establish SQL recovery.
Pure protocol and supervision tests also run in the complete native release suite.
Host effect/outbox helper migration belongs to PG-4; legacy migration to PG-5.

## Accumulated storage and upgrade

Schema **7** adds `task_history`, `workflow_commands`, and `attempt_fields`.
Each key includes the instance and its parent identity. Parent foreign keys cascade
child deletion. Each encoded child still has the **4 MiB**, **200,000-node**,
**depth-64** codec limits; public budgets are unchanged.

Tasks store one ordered history entry per row. Workflows store one receipt per
command, including retained command audit. Attempts normally remain inline; when
input, result, frozen retry certificate and accounting exceed the aggregate codec
limit, their result fields are stored separately. SQL charge/held/pending-work
projections continue to use the original native record, never a storage marker.

A versioned tuple marker in the parent describes the collection. Its type is
distinct from native lists/maps, so no legacy command ID can collide with it. Every store read path
hydrates exact native lists/maps in the same fenced repeatable-read snapshot.
Missing entries, invalid versions and inconsistent counts fail closed. Concurrent
reader/writer tests retain one coherent parent/children snapshot. Writes
compare SHA-256 payload hashes to avoid rewriting unchanged evidence, and delete
obsolete children inside the parent transaction. No engine or dashboard code
consumes the physical markers. No evidence is truncated to meet the row cap.

Schema 7 is additive and needs no payload backfill: existing inline schema-6 rows
remain byte-identical and readable, then normalize on a later write. Migration
checksums and catalog fingerprints remain enforced. Older binaries fail their
schema check; this is a forward upgrade, not downgrade support. Administrative
migration and renewed runtime grants are explicit host operations.

Child reads use keyset pages of 32. **The native returned record still materializes
the complete collection.** Memory, transaction duration and history throughput
therefore depend on retained evidence. This fixes representation correctness; it
does not establish PG-6 performance limits or introduce retention/receipt expiry.

## Record-size inventory

| Native record | Bound or storage treatment |
| --- | --- |
| Workflow | Submission/definition are bounded public messages, fixed step/status/identity maps; command receipts now separate. Continuation, delayed retry and pending retry retain only current control state. |
| Task | Ordered history separated; task metadata derives from a bounded workflow definition. Latest dependency output and all earlier evidence remain unchanged. |
| Attempt | Public intent/result and frozen retry certificate may coexist; aggregate overflow now separates result fields. Corrections are limited to 32; reconciliation replaces current state and caps inspections at 32. |
| Activity/report | 64 rolling records of at most 4 KiB; 32 report revisions, with at most 8 identities and 16 counters per report, plus previous/baseline measurements. Report command byte limits and bounded strings prevent unbounded history entries. |
| Bulk | At most 20 explicit targets/outcomes. No append-only history within a batch row. |
| Schedule | One bounded public template and current state; commands and occurrences are independent rows. |
| Capacity/budget/outstanding control | Current scalar setting; immutable command receipts are independent rows. |
| Events, costs, notifications | Independent rows. Native notification content is a workflow summary plus bounded step summaries; it does not copy attempt output/history. Host adapter delivery metadata must satisfy the private codec, as do all trusted direct-store extensions. |

Public accepted payload parity does not promise arbitrary Erlang terms, unlimited
host configuration or oversized direct-store imports. PIDs, references, functions,
unknown atoms, unsupported encodings and over-limit individual child values still
fail closed. Offline legacy import validation is PG-5.

## Transaction audit

The native core has **36 explicit transaction call sites**. The table groups every
site by module and transaction entry function. Nested store reads/writes stay on
the pinned connection; they do not introduce a second commit or policy callback.
Clock reads, hashing, validation and pure projections may repeat after a confirmed
serialization/deadlock rollback. External work and acknowledgements do not.

| Module / entry functions | Sites | Inside the retryable body | Outside the body |
| --- | ---: | --- | --- |
| `loom_workflow`: save, recover | 2 | Revision compare, retention/audit, tasks/attempts, event and workflow state | Supervisor recovery/start and callers' policy |
| `loom_task`: state enter, transition | 2 | Task/attempt/event persistence | Owner message and state-machine reply |
| `loom_project_coordinator`: stop_workflow, workflow_status | 2 | Fresh state, revision and lifecycle transition | Cancellation casts and readiness messages |
| `loom_scheduler`: enqueue, finish | 2 | Admission/repair checks, counters, budget/capacity totals and intent/result persistence | Repair authorization, worker dispatch, volatile capacity release |
| `loom_continuation`: prepare, commit, activate | 3 | Receipt/revision/compatibility checks; retry certificate, task reset, continuation state | Policy, stopping/starting project tree |
| `loom_retry_schedule`: command, blocked | 2 | Receipt/revision checks and current retry state | Policy and dispatch through continuation |
| `loom_reconciler`: prepare, record | 2 | Admission, saved evidence, usage and optional task settlement | Module loading, inspection/cancellation jobs, result/usage authorization |
| `loom_usage_correction`: apply_command | 1 | Exact attempt comparison, receipt uniqueness, correction and audit | Host settlement policy |
| `loom_schedule`: command, claim_due, finish | 3 | Current schedule, occurrence/receipt, deterministic occurrence identity | Authorized-transaction policy callback; submission/dispatch after commit |
| `loom_budget_control`: initialize, change | 2 | Setting/receipt and revision checks | Final policy once after writer admission, outside SQL transaction |
| `loom_outstanding_control`: initialize, change | 2 | Setting/receipt and revision checks | Final policy once after writer admission, outside SQL transaction |
| `loom_capacity_control`: initialize, change | 2 | Setting/receipt and revision checks | Policy; volatile capacity updates/dispatch after commit |
| `loom_bulk`: bind, save | 2 | Batch identity and individual outcome | Global driver lock, policy and command fan-out |
| `loom_activity`: save | 1 | Refreshed shared activity/report row, capture bound and append | Active-attempt/policy checks, host redaction; sync after commit |
| `loom_attempt_reports`: submit | 1 | Target recheck, expected revision, immutable report audit | Host policy; sync after commit |
| `loom_measurements`: record, workflow | 2 | Active-attempt check, report persistence or coherent aggregate | Callback/policy; sync after commit |
| `loom_query`: history_call, collection, with_workflow | 3 | Coherent records and pure bounded projections | Per-resource policy, executor inventory and telemetry callbacks |
| `loom_usage_view`, `loom_reservation_view`: project | 2 | Scoped attempt snapshots and ownership recheck | Cohort authorization and output calculation |

The reconciler's adapter lookup inside admission only reads registration and
`function_exported`; host `on_load` is resolved before entering the transaction.
`loom_budget:verified` runs before persistence; `loom_budget:admit` only reads
configuration and stored totals. Query callback closures are internal projections,
not supplied host functions. Notification delivery occurs after its own stored
notification commit. Existing test guards reject policy execution inside a PG
transaction and reentry from an authorized-transaction policy callback.

The cost-reconstruction fold is an internal pure map accumulator; it does not
update volatile counters inside the paged SQL read.

Store internals (`put/get`, conditional commit, collections, correction indexes,
counters and scoped queries) perform SQL/codec work only. Migrations have their
own administrative transaction and no host callbacks. Host-facing effect/outbox
transactions remain the explicitly separate PG-4 work.

## Failure matrix

| Condition | Contract / regression |
| --- | --- |
| Statement/lock/checkout/transaction timeout, cancelled query, connection loss | Bounded failures, no SQL/vendor details in public response; foundation/store tests and full connection-outage engine test. |
| Serialization or deadlock | At most three attempts within one deadline, only after confirmed rollback; real conflict/deadlock, exhaustion and writer-admission tests. |
| Revoked policy, stale revision, replay conflict | No partial write; native command tests and authorized transaction fixture. |
| Lost owner or stale epoch/session | Old handle fenced, owner tree stops, no automatic reacquisition; explicit restart conservatively suspends uncertain work. |
| Lost COMMIT reply | `unavailable`, durability `unknown`; no automatic command replay. Dedicated TCP proxy observes the committed result before dropping/holding replies. |
| Command service/caller death or timeout | May follow commit; receipt recovery with the same identity, no duplicate operation. |
| Operational error after an earlier command commit | Conservatively `unavailable`, durability `unknown` for Control. A later sync/read failure cannot prove that the whole command rolled back. Query errors remain ordinary `unavailable`. |
| Invalid record/encoding, transaction misuse, callback programmer error | Fail closed; not disguised as ordinary database unavailability or automatically retried. |
| Oversized child or interrupted collection write | Parent, children, counter and prior writes roll back together. |
| Corrupt/missing collection part | Read fails closed; no partial list/map reaches native consumers. |

The boundary test enumerates every operational error class for both Query and
Control, plus transaction/codec errors that must propagate. Unknown outcome does
not authorize a new command identity; use retained receipts and the documented
reconciliation/replay contract.

## Reproduce

On the qualified Linux workstation, from the repository root, use new output
paths. The release runner expects installed Mix/npm dependencies; on a fresh
checkout, run `MIX_ENV=test mix compile` in `packages/loom_code` first to prepare
the generated C guard before the test build. PostgreSQL qualification uses only
disposable local databases and removes its own Docker project:

```sh
taskset -c 1-4 env ERL_FLAGS='+S 4:4 +sbt db' \
  python3 scripts/check_postgres_engine.py --output /tmp/loom-pg3-check

taskset -c 1-4 env CHROMIUM_PATH=/path/to/chromium \
  python3 scripts/check_d3_release.py --output /tmp/loom-pg3-release-check
```

Read each `report.json` and the PostgreSQL `native-coverage.json`. Source digests
must match. There are no paid model calls. The live preview at port 4115 is not
restarted, migrated or seeded.

## Qualification results

`/tmp/loom-pg3-final-4/report.json` passed on base revision `356c102` and source
SHA-256 `37476540adc81a5ef39ff151d87ef99ad714b91aebfb6fb89bd9b77746d072f4`:

- Foundation **4**, store **8**, engine **2**, fresh-VM **1**, and payload/collection
  **5** tests passed. The collection stage took **19.48 seconds** and includes
  four validated 1,048,000-byte task results, a receipt map exceeding 4 MiB,
  combined large input/result/certificate, rollback, concurrent snapshots, exact
  reopen, old inline rows, marker-key collision, corruption and deletion checks.
- **188 native tests**, **184 PostgreSQL instance starts**, **321.48 seconds**.
- **39 SDK tests**, **11.38 seconds** including runner overhead.
- The fault proxies observed exactly **one dropped store COMMIT reply** and
  **three withheld engine COMMIT replies**. Disposable database cleanup passed.

The first development run (`/tmp/loom-pg3-final-1`) passed earlier stages but found
a missing required envelope field in the new collection fixture. It was corrected
without relaxing validation. The second run passed payloads but was deliberately
interrupted during native parity after review identified a possible legacy
command-ID collision with map-shaped markers. Tuple markers and a regression
fixture resolve that issue in the final run. Both diagnostic reports are retained;
neither is counted as final qualification.

The third database run passed before the release gate found a stale six-migration
assertion in `check_embedded_package.py`. The assertion now checks schema 7, and
the fourth database run qualifies the exact final source including that update.

`/tmp/loom-pg3-final-release-4/report.json` qualifies **all 29 release stages**,
**581 suite tests** (266 native, 39 SDK, 65 Code, 63 dashboard, 11 remote, 135 host,
2 retention) and **two fresh consumer tests** on the same source digest.
Browser qualification passed in **93.52 seconds**; both package consumers,
production releases and restore checks passed. `/tmp/loom-pg3-final-results.json`
joins the final database and release evidence. Release qualification ran in an
isolated copy with an identical source digest, on CPUs 6–9; PostgreSQL uses CPUs 1–4. Initial isolated
runs retained setup failures: missing Mix dependency caches, then a missing
build-directory link to the generated C process guard. Dependencies were copied
from the pinned local cache and `MIX_ENV=test mix compile` completed the guard
build/link setup. The Code suite subsequently passed all 65 tests. No production
code, test assertions or timeouts were changed for these setup failures. Reports
`final-release-2` and `final-release-3` remain intact; continuation preserves their
passed stages with explicit log/report references on the same source digest.

PG-4 host effect/outbox helpers, PG-5 offline migration, PG-6 PostgreSQL full-host
release/backup/restore/performance qualification, PG-7 live cutover and PG-8 Mnesia
removal remain separate required phases of the overall transition.
