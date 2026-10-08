# Durable reservation cohort totals

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

Implemented D4 slice, 2026-09-18, extending [local execution visibility](execution-observability.md).
This is a read projection of existing attempts, not a new capacity ledger or admission policy.

## Public contract

`Loom.list/3` and `Loom.aggregate/3`, with `include_execution: true`, now return an
object in `execution.outstanding_reservations` (under `aggregate` for list). It
replaces the earlier `null` placeholder. The creation cohort, search, status,
instance, exact scope and per-workflow `read` authority determine membership before
reading attempt records. Pagination does not change totals. Denied/foreign runs
contribute no counts and consume none of the attempt-read budget. The preceding
creation-candidate bound still applies before read filtering.

An available reservation object contains:

- `status: available` and its own `as_of_unix_ms`.
- `total_attempts`, `held`, `released`, `denied` across **all stored attempts** of
  matching readable workflows, including prior retries and terminal history.
- `held_by_state`: queued, running and uncertain counts, summing to `held`.
- `limit_kind`: `finite`, `unlimited` or `hidden`; `max_outstanding` is an integer
  only when finite, otherwise `null`. A finite zero closes admission; it does not
  cancel existing reservations. `observe_capacity`, with resource
  `#{instance_id => Id}`, permits disclosure of both shared worker and outstanding
  ceilings. It does not grant additional workflow visibility.

The implementation calls the same `loom_operation_capacity:projection/1` rules
used by per-attempt evidence and backed by native admission. Queued/running
reservations count; dispatched uncertainty and legacy uncertainty without proof
of non-dispatch remain held. Explicitly unadmitted attempts are denied, including
budget refusal. Interrupted queued work proven never dispatched is released.
Terminal/superseded attempts are released according to the existing rules. A
released operation can still have unknown monetary usage or incomplete remote
cleanup. No reservation is mutated, recreated or released by this read.

The current ceiling now comes from the
[durable runtime setting](runtime-outstanding-capacity.md), read in the same store
snapshot as the attempts. Startup defaults do not override a persisted setting.
The ceiling is shared across the entire instance. **Visible totals are not
instance utilization or free capacity.** Other scopes, time ranges and unreadable
workflows can hold reservations. The dashboard labels that boundary alongside the
separate local worker counts; remote worker health remains unknown.

## Bounds and consistency

`attempt_scan_limit` accepts 1..10,000, default 10,000, on list and aggregate.
It bounds matched attempt records across all readable workflows, including settled
history. It is used only with `include_execution: true`; changing it does not
invalidate page cursors. Overflow returns only
`outstanding_reservations: %{status: :query_limit_exceeded}`, with no partial counts.
Run totals, operation states and local observations remain available. Narrow the
range or filters, or raise a lower caller limit up to 10,000. A single workflow
whose history exceeds the maximum cannot be fully summarized by this projection.
There is no eviction, history truncation, or held-only shortcut to fake completeness.
The containing execution projection's step/version/response-size bounds still apply.

An ordered ownership index locates attempts by workflow ID without scanning unrelated
attempt bodies. Traversal is bounded to the requested keys plus a key lookahead;
there is a prefix lookup per selected workflow. Record-count bounds are not byte,
end-to-end latency, peak-memory or concurrency guarantees: payload sizes, cohort
selection and policy/store contention still matter. Admission retains its existing
instance-wide attempt scan; this slice does not optimize or change admission.

The workflow/step snapshot, durable attempt snapshot and local service observation
are separate reads with separate timestamps. Filter membership belongs to the first
snapshot. The attempt read locks the index against insertion/deletion, then reads
records coherently; transactionally settled groups cannot appear half-settled.
Current workflow ownership is rechecked in that transaction. Missing/moved workflows
return `cohort_changed` with no counts, and the dashboard waits for its next poll.
Host policy callbacks remain outside storage transactions. As with other APIs,
authority is checked per query and cannot recall content already delivered.

Mnesia gathers keys before reading records to avoid transaction-bookkeeping growth
on interleaved traversal. The index read lock covers the shared physical table, so
insert/delete work in other namespaces can briefly wait too. Status-only updates
keep their index key and require record locks, not an index rewrite. ETS stages index
writes under its existing local transaction lock and remains ephemeral.

## Schema 3, upgrade and restore

Mnesia store schema 3 adds ordered `disc_copies` table `loom_execution_index`,
attributes `[key, value]`, record name `loom_execution_index`. Ownership keys are
`{Instance, WorkflowId, AttemptId}` and the per-instance readiness marker is
`{loom_execution_index, {Instance, ready}, 3}`. It indexes stored binary ownership
keys only; lifecycle interpretation and authority remain in core. Execution insert,
owner-key change and delete maintain the index atomically with the original record.
Status changes require no derived-state update. ETS uses an unnamed equivalent table.

Opening schema 2 validates its creation-index readiness, takes a full
`loom-before-schema-3-*.backup` for namespaces containing projects or attempts, then
transactionally rebuilds that namespace's execution keys and advances its marker.
Schema 0/1 take their existing migrations first. Missing schema-3 execution readiness
fails with `incomplete_execution_index`; missing creation readiness continues to
fail separately. Unsupported future versions fail closed. Schema-2 binaries reject
the schema-3 marker, rather than silently writing without maintaining its index.

Hosts must quiesce writers for upgrade. Backfill is administrative work over existing
records and is not governed by query scan limits. Allow backup/disk/time capacity.
Receipts, workflow/attempt identities, counters, timestamps, capacity and usage
evidence remain unchanged. Schema-1/2 import receipts remain replayable under their
original compatibility rules; schema-3 receipt replay requires both index readiness
markers. Newly imported executions populate the index through normal store writes.

The [full backup inventory](backup-restore.md) now includes the execution index and
its readiness markers. Quiescent complete restore, including older schema-2 backups,
is supported and tested. Mixed-version writing, live/partial restore, arbitrary dirty
record/index edits and selective archive/import repair remain unsupported. Readiness
markers do not detect arbitrary missing individual index rows; a host must preserve
the full backup manifest. Restart never treats missing derived state as an empty
reservation ledger.

## Qualification and measured baseline

Tests cover ETS/Mnesia bounds, ownership moves/deletes/status updates, rollback,
namespace isolation, schema-2 actual backup restoration and missing readiness.
The abrupt three-VM store fixture preserves committed index ownership and rejects
uncommitted inserts/moves. Native cohort tests cover hidden/foreign history,
legacy uncertainty, budget/capacity denials, settlement, zero/hidden/unlimited
ceilings, filter/page independence, transactional concurrent settlement and changed
ownership. The existing commit/reopen/full-restore fixture now queries retained held
reservations. Import tests verify restored counts and fail closed on missing index
readiness. SDK/component/host/browser tests cover display, remote settlement with
zero local workers, revocation, reconnect and mobile layout.

Run `MIX_ENV=test mix run ../../scripts/check_dashboard_reservations.exs` from
`packages/loom_dashboard`. Synthetic records have one operation per workflow and
three attempt records: queued, dispatched uncertain and completed. Ten percent are
in another tenant; stable per-ID policy denials further reduce the readable cohort.
No operation/provider runs. Twenty warm samples on September 18, 2026:

| Backend | Stored runs / attempts | Readable attempts | Reservation status | Full query p95 | Narrow query p95 |
| --- | ---: | ---: | --- | ---: | ---: |
| ETS | 100 / 300 | 234 | available | 1.849 ms | 0.879 ms |
| ETS | 1,000 / 3,000 | 2,358 | available | 37.108 ms | 1.341 ms |
| ETS | 5,000 / 15,000 | 11,778 | attempt limit | 270.922 ms | 1.231 ms |
| Mnesia | 100 / 300 | 225 | available | 8.727 ms | 3.961 ms |
| Mnesia | 1,000 / 3,000 | 2,385 | available | 106.140 ms | 3.225 ms |
| Mnesia | 5,000 / 15,000 | 11,916 | attempt limit | 410.110 ms | 5.756 ms |

The narrow query covers at most 50 timestamp positions, at most 45 same-scope
workflows and 135 attempt records. Full-query measurements at 5,000 are the optional
attempt-limit path, not complete reservation totals. Earlier execution-cohort
benchmarks used different definitions and no attempts, so these are not direct
speedup/regression comparisons. Store-table memory at 5,000 runs/15,000 attempts was
29,646,256 bytes (ETS), 35,864,144 bytes (Mnesia), including indexes. This excludes
peak VM/query memory. Shared-machine timings and synthetic idle histories are not
active-worker, concurrent-viewer, distributed or production scale qualification.
See [validation history](../validation.md) for the combined candidate evidence.

D4 remains open: remote executor inventory/health, throughput/latency time buckets,
usage totals, telemetry, scoped navigation and representative concurrent load.
