# UX-05 retained timing contract

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

Updated 2026-09-27. The optional timeline presents recorded engine attempts and
retained dependency/approval wait occurrences. Graph remains the default. It is
not a complete execution trace. Explicit instrumented model/tool reports follow
the [attempt span contract](attempt-spans.md), including [selected CLI mappings](provider-spans.md).
Declared [child-run relationships](child-runs.md) now provide exact parent/attempt links.
Unqualified provider formats remain explicitly unreported.

## Evidence and recording

| Evidence | Source | Display |
| --- | --- | --- |
| Queue / execution | Scheduler admission, dispatch and settlement endpoints | Separate intervals on a shared UTC axis |
| Dependency wait | Entry/exit of `waiting_dependencies`, only for steps with prerequisites | One identifiable row per retained occurrence |
| Approval wait | Entry/exit of `waiting_gate` | One identifiable row per retained occurrence, with exit outcome |
| Admission relationship | Dependency readiness occurrence bound once in execution-intent commit | Nullable following attempt ID; never guessed from timestamp proximity |
| Retry | Separate execution identity and ordinal | Separate attempt row; no repeated inherited dependency wait |
| Gaps | Difference between independently recorded phase boundaries | Preserved; not filled with guessed dependency or queue time |
| Concurrency | Overlap on the recorded axis | Does not establish causality or CPU utilization |
| Model/tool calls | Explicit IDs, parent IDs and producer wall-clock endpoints | Nested rows under the selected attempt; reported timing, no inferred end |
| Logs / events | Independent retained audit history | Never paired to synthesize spans |

Boundaries share the authoritative status transition's timestamp, revision and
transaction. Duplicate commands and unrelated updates do not move them. Dependency
release can close a dependency wait and open approval at the same boundary.
Cancellation, failure, rejection and uncertainty preserve distinct exit statuses.
Dependency duration includes readiness notification/processing delay; it is not a
measurement of a particular predecessor's work. Root startup is not dependency wait.

Newly recorded dependency readiness can link to its following admitted attempt.
The link is saved atomically with the execution intent, consumed once, and cleared
when that readiness state is left. Legacy occurrences without this recording
marker remain unlinked. Waits are siblings of attempts, not nested execution spans.

Clock source is engine wall-clock milliseconds. Open waits show known boundaries
without extension to browser time. Missing boundaries remain null. Equal endpoints
have zero duration and boundary dots, not invented positive bars. Reversed endpoints
preserve raw evidence but produce no interval or duration. Uncertain external effects
may continue beyond recorded engine execution.

## Durable occurrence history and retention

`loom_wait_timing` retains the current record and a newest-first archive per
step/kind. Each public occurrence has a stable `wait_id` (task identity, kind,
monotonically increasing occurrence), `kind`, `occurrence`, `state`, start/end
milliseconds and revisions, duration, exit status, and nullable `attempt_id`.
Only recorded new admissions populate that relationship.

There are two retention bounds: at most **64 occurrences per step/kind**, and
**256 archived occurrences across a workflow**, in addition to each current record.
Oldest archived revisions are evicted deterministically; unknown revisions sort
oldest. This bounds growth inside the existing durable project record without a
schema migration. Counts survive eviction. `wait_coverage` reports retained count,
occurrence count, omitted occurrences, earlier-history uncertainty and both limits.
Retention is independent of events and attempt retention; it does not promise a
permanent complete audit trail.

Old latest-only maps are read unchanged. Their one known interval becomes part of
the archive on the next entry; previously overwritten occurrences remain omitted.
Workflows predating timing capture retain unknown earlier coverage. Closing an
unrecorded legacy wait records only its end. No event reconstruction or timestamp
inference fills missing boundaries. Compatibility `dependency_wait`/`approval_wait`
fields continue to expose the latest interval and latest-only coverage semantics.

## Retained-attempt paging contract

`Loom.attempts(instance, context, workflow_id, options)` wraps authorized native
`attempt_list`. Options: `limit` 1–100 (default 40), opaque `cursor` up to 1024 bytes,
`attempt_scan_limit` 1–10,000 (default 10,000), and boolean `include_waits` (default
false). Unknown/malformed fields are rejected. Every read checks current scope and
read authority and rechecks ownership inside one read transaction.

Default mode preserves attempt-only membership and ordering: definition order,
then numeric attempt ordinal and identity. Unattempted steps have null attempts.
Legacy latest-wait fields remain additive metadata, independently of page membership.

With `include_waits: true`, each retained occurrence is a row with `attempt: null`
and a `wait` map. Attempts and waits share the page limit. A placeholder remains
only when a step has neither. Rows follow definition order, then recorded start
time (queue time for attempts, wait entry for waits; fallback to the next known
boundary, otherwise unknown sorts first). Stable identities break ties. This
ordering is presentation, never an ownership assertion. Membership/reordering
changes invalidate cursors rather than silently skipping or duplicating records.

Responses contain workflow/revision/as-of identity, `include_waits`, rows, total
rows/attempts, offset/limit, previous/next cursors and whole-retained-set timing
bounds. `step_timings` supplies current status, full retained attempt count and
per-kind `wait_coverage` for only the distinct steps on the page. Payloads/logs are
absent. Bounds include workflow creation, all retained attempts and waits.

Cursors bind instance, exact scope, workflow, page size, mode and ordered membership.
They grant no authority. Wrong bindings/malformed cursors return `invalid_cursor`;
new attempts/waits, eviction or changed ordering return `stale_cursor`. Closing an
ordinary known-start interval preserves its identity and ordering. Reads are
current coherent snapshots, not a frozen multi-page export. On failure the UI clears
page rows and requires refresh; it never falls back to the snapshot's latest-five tail.

The native attempt scan fails on overflow instead of returning partial results.
PostgreSQL parent-record transfer remains capped at 64 MiB and skips operation-field
children; existing query worker time/heap limits still apply. Wait metadata has the
bounds above. There are no per-row database queries. Existing attempt-only cursors
retain their binding format; timing-mode cursors are distinct.

## Dashboard layout and navigation

Steps have expandable summaries. Each summary draws the **separate current-page
intervals and dots**, preserving gaps; it never substitutes a start-to-finish bar.
Expanded children show independent wait occurrences and attempts in page order.
Clicking a summary selects that step in the inspector as well as toggling its
children; keyboard activation does the same. The selected summary is highlighted.
Nested interval links retain their exact attempt/wait target.
Retry steps and repeated wait kinds default open. Simple steps default compact;
a directly selected attempt/wait opens its group on a fresh mount. Expand all,
Collapse all and individual choices survive live patches, paging and tab switches
within the mounted run and reset when the run changes. Keyboard disclosure and
mobile return focus remain supported.

Split step groups disclose shown/retained record counts. Summary coverage notices
show omitted/unknown earlier waits. Attempt links preserve exact attempt identity;
wait links carry the stable `wait` selection and show its boundaries/outcome in
**Step wait history**. An explicit recorded following-attempt ID can be inspected
without assuming that all step waits belong to the current attempt. Off-page or
evicted selection is disclosed rather than replaced by the latest interval.

The full-width graph/timeline remains above the inspector/history pair. No new
History tab is introduced. Selecting an attempt reads at most 64 explicit spans
with one additional bounded query. A `span` link selects its exact evidence;
step/attempt/wait changes clear it. Producer reports outside engine axis bounds
remain unplotted and retain raw endpoints in the inspector. Declared child-run links
use [immutable submission references](child-runs.md) and a separate bounded query
for the selected attempt. No span or parent is inferred from log text or bar overlap.
