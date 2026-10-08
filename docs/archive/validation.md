# Validation history

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../README.md) and
> [current status and roadmap](../internal/roadmap.md). Original evidence and limits remain below.

## 2026-09-27 — UX-05 completion: declared child runs and integrated checks

Completed the remaining [child-run contract](design/child-runs.md), including
atomic submission/indexing, immutable exact parent step/attempt/span references,
64-child retention, fresh target authorization, bounded paging, current child
status and dashboard navigation in both directions. Query policy callbacks remain
outside database transactions. API telemetry includes the complete related-read
result and adds one fixed child-run series (20 series / 321 Prometheus samples).

The manual sample adds nested, failed and completed children. Child links preserve
workspace and originating list context while clearing unrelated child/parent
selection, timeline cursors and action parameters. Child status is authoritative;
no child interval is fabricated within a parent's execution bar. Existing retained
waits, expandable summaries, immediate selection, graph default and the lower
inspector/history arrangement are preserved.

Validation on the final implementation:

- Native protocol, attempt history, approval/dependency timing and telemetry:
  **28 passed**.
- SDK suite: **49 passed, 2 skipped** (existing opt-in cases); final child contract
  includes rollback when the parent completes between preflight and commit.
- Dashboard package: **96 passed**; Loom Code package: **77 passed, 1 excluded**.
- Disposable PostgreSQL: **4 span contracts and 5 child contracts passed**;
  dashboard host timeline/navigation tests: **21 passed**. Child tests cover
  replay after completion, conflicting references, denied/cross-scope access,
  independent cancellation, nested runs, log eviction, bounded paging and the
  64-child ceiling. Test instances use random identities across invocations.
- Chromium: full graph/timeline regression, exact attempt/wait/span selection,
  overlap, missing finishes, tabs, zoom, mobile focus, polling/reconnect, child
  and grandchild links, failed-child status, exact parent restoration, workspace
  preservation, and fresh-host-VM persistence passed on disposable PostgreSQL.
- Architecture boundary and `git diff --check` passed. No live or paid provider
  calls were used. CLI coverage remains the documented offline protocol profile.

Artifacts/logs: `/tmp/loom-ux05-spans-validation/`. The full timeline runner used a
fresh seeded disposable database: the earlier span sample database correctly
refused reseeding because it already contained runs. An initial native telemetry
expectation was updated to exercise the additional query. Reusing SDK test IDs
across VMs was corrected in the new child tests; a fresh run then passed.
The persistent preview was refreshed without seeding, migration or data reset.

UX-05 is closed for its documented supported profile. Additional provider formats,
remote span ingestion and recursive workflow control remain separate extensions.

## 2026-09-27 — Qualified CLI span adapters

Loom Code now records Codex/Claude tool lifecycles, optional Claude main-session
model-message intervals and complete OpenCode tool snapshots through the public
span SDK. Correlation uses explicit provider identities in a fresh opaque namespace;
provider payloads and raw IDs are excluded. New `adapter_observed_unix_ms` reports
are labeled as observed CLI intervals in the dashboard, distinct from producer
execution timestamps. Missing boundaries, ambiguous model streams, withheld lines,
redaction failures and provider exit do not synthesize finishes. Claude JSON null
parents are also handled correctly by existing usage/attribution parsing.

Validation: **44 focused coding-package tests**, including **8 span mapping tests**
and **4 executable CLI/native-worker integration tests**, passed. They cover exact
identity, overlapping calls, parent links, duplicates, bounds, privacy, redaction,
failed CLI exit, fragmented/oversized lines and independent numeric usage. **4 SDK
span tests** and **5 dashboard span component tests** passed. Architecture and
whitespace checks passed. Protocol references and scope are in
[provider spans](design/provider-spans.md). No paid/live provider was invoked;
these are offline protocol fixtures, not new live-provider qualification. Native
storage/query contracts are unchanged except for the additive clock value; the
PostgreSQL suites from the preceding slice were not repeated. The persistent
preview was refreshed without migration, seeding or data reset; read-only Chromium
verified existing-run Graph/Timeline navigation and empty legacy span coverage.

## 2026-09-27 — Explicit model/tool span recording and inspection

UX-05 now supports explicit model/tool snapshots via the owning worker's redacted
activity callback, with independent bounded retention, immutable identities,
parent/depth checks and scope-authorized `Loom.spans/6` reads. The SDK exposes
`Loom.Span.start/4`, `finish/3` and raw snapshot reporting. The dashboard loads one
selected attempt's spans, preserves exact selection through tabs/reload, and shows
producer clocks with millisecond precision. Missing or reversed endpoints are not
invented. Ordinary CLI events and child-run relationships remain unsupported.

Validation: **27 native protocol/query/telemetry tests**, **32 SDK span/activity/
measurement/telemetry tests**, **4 PostgreSQL span tests**, **93 dashboard component
tests**, and **21 PostgreSQL host timeline/navigation tests** passed. The four
span component tests passed again after the final timestamp refinement. Native
and SDK telemetry cardinality assertions now include the fixed `spans` query.
PostgreSQL fixtures use unique workflow IDs so repeated VM runs cannot replay old
submissions.

Chromium passed overlapping synthetic calls, missing end, exact immediate selection,
tabs, reload/reconnect, mobile focus/overflow and clearing span selection on a graph
step change. A fresh host VM read the same PostgreSQL span IDs and timestamps.
`/tmp/loom-ux05-spans-validation/` contains logs, screenshots and restart evidence;
`scripts/check_dashboard_spans.cjs` retains the browser regression. Architecture,
syntax and whitespace checks passed. Assets rebuilt. The persistent preview was
restarted with no migration, seed or reset; read-only navigation verified legacy
empty span coverage. No paid providers were invoked. Task-owned disposable database
volumes and credentials were removed after verification.

## 2026-09-26 — Preserve selection across execution views

Graph/Timeline switches now preserve explicit step, attempt and wait selection
instead of promoting a graph-selected step to its latest attempt. The selected
step summary is highlighted when entering Timeline.

Validation: **20 focused timeline/navigation component tests** passed. Read-only
Chromium verified draft, review and accept across both views and reload, plus
explicit attempt/wait selection round trips without browser errors. Evidence:
`/tmp/loom-view-selection.cjs`. Host and browser regression coverage was extended;
the database-backed host suite was not rerun for this presentation change.

## 2026-09-26 — Immediate timeline selection feedback

Timeline selection now updates locally in the click handler, alongside expansion,
then reconciles with server navigation. Exact wait/attempt links share the same
immediate highlight. Pending presentation state clears on completed navigation,
another destination or disconnect; inspector evidence still comes from the server.

Read-only Chromium checks with 350 ms simulated LiveView latency passed synchronous
highlight/expansion, rapid step changes, repeated-click collapse, exact wait/attempt
selection and polling reconciliation without browser errors. Evidence script:
`/tmp/loom-instant-selection.cjs`. The dashboard browser regression now asserts the
selection and expansion immediately after activation, before a server response.

## 2026-09-26 — Timeline selection and inspector refinements

Each summary click selects the step and toggles its children, including when an
already expanded step was not selected. Collapsing keeps the step selected.
Only one timeline row is highlighted, with a left accent; indentation conveys
child rows without tree connector lines. Wait headers use the attempt header
style. The attempt list stays available during wait selection, while unrelated
attempt details remain hidden.

Validation: **20 focused timeline/navigation component tests** passed. Read-only
Chromium checks passed mouse and keyboard selection/toggling, polling persistence,
exact wait/attempt links, matching inspector accents, mobile navigation and overflow
checks, without browser errors. Evidence scripts and screenshots are
`/tmp/loom-summary-selection.cjs`, `/tmp/loom-wait-inspector-style.cjs` and
`/tmp/loom-wait-inspector-style.png`. Assets rebuilt and whitespace checks passed.
The persistent preview was refreshed with its data preserved.

## 2026-09-26 — Step summary selection

Summary activation now selects the step in the inspector as well as toggling the
children. The selected step is highlighted. Navigation clears previous attempt/wait
selection; nested interval links keep their exact targets. Mouse and keyboard
activation share the same server-built route and preserve local disclosure state.

Validation: **13 timeline component tests** passed. Focused read-only Chromium
checks against the refreshed preview passed step switching, highlight, collapse
persistence through polling, stale wait/attempt selection clearing, nested wait
navigation and mobile inspector switching, without browser errors or overflow.
Evidence: `/tmp/loom-summary-selection.json`. Assets rebuilt; syntax and whitespace
checks passed. Preview data was preserved.

## 2026-09-26 — Retained wait occurrences and expandable step timelines

Dependency and approval waits now retain individual occurrences, with stable IDs,
recorded boundaries and explicit coverage. Admission links a newly recorded
readiness occurrence to its following attempt atomically and once. Legacy waits
remain unlinked; previously overwritten history stays unavailable. Retention is
bounded per step/kind and across the workflow. Opt-in timing pages include waits
alongside attempts; default attempt-only paging remains compatible.

The dashboard uses expandable step summaries that preserve individual intervals
and gaps. Retries/repeated waits default open; Expand all / Collapse all and local
choices survive polling. Exact wait selection focuses the inspector on the wait,
with a link to its recorded following attempt. Paging and off-page coverage remain
explicit. Graph default and the inspector/history geometry are preserved.

Validation: **22 native timing/protocol tests**, **10 native timing/paging tests
on PostgreSQL**, **24 SDK workflow tests**, and **89 dashboard component tests**
passed. **19 PostgreSQL host timeline/navigation tests** passed before the final
inspector refinement; the **6 focused timeline tests** passed again afterward.
Focused desktop/mobile Chromium checks passed expansion/collapse persistence,
keyboard disclosure, exact wait/attempt targets, following-attempt navigation,
five tabs, reload/reconnect, zoom/scroll and mobile return focus, without browser
errors or overflow. Assets built; architecture, syntax and whitespace checks passed.
Evidence: `/tmp/loom-ux05k-validation/` and `/tmp/loom-wait-history-*.log`.

The persistent preview passed separate read-only Chromium inspection
(`/tmp/loom-ux05k-preview.json`); its PostgreSQL data was preserved. No paid providers
were called. Only task-owned disposable validation databases and credentials were
removed. The standalone PostgreSQL harness was restricted to current app paths
because an unrelated stale `_build/test/lib/loom` artifact shadows `loom_api`.

## 2026-09-26 — Align dependency waits with the main timing track

Dependency-wait segments and boundary dots now align vertically with queue,
execution and approval timing at the same height. Removed the lower band and
its reserved row height. Waits retain their step-level label and independent link;
actual attempt marks take precedence where timing records overlap. Unknown waits
remain unmeasured, with details in the inspector. No timing ownership is inferred
from visual alignment.

Validation: **89 component tests** and focused Chromium desktop/mobile checks
passed. Browser assertions compare wait/execution vertical coordinates and bar
heights, click both segments to verify distinct targets, and retain existing
zoom, paging navigation, reload, mobile focus and geometry coverage. No JavaScript
errors or overflow. Assets built; syntax and whitespace checks passed. Evidence:
`/tmp/loom-ux05j-validation/`. No backend changes or paid providers. The refreshed
persistent preview passed read-only inspection (`/tmp/loom-ux05j-preview.json`);
its data was preserved. Only disposable validation resources were removed.

## 2026-09-26 — Visible dependency waits in the flat timeline

Added a labeled thin dependency-wait band within the first visible row for each
step on a page. It has its own step-only inspector link and remains independent
of attempt bars, exact attempt links and execution duration. There are no extra
rows or groups. The latest wait is shown once per step on each page, never copied
onto every retry; open/missing/reversed intervals remain unmeasured. Inspector
coverage and boundary details remain available.

Validation: **89 component tests**, **19 PostgreSQL host tests** and focused
Chromium desktop/mobile checks passed. Coverage includes unchanged retry durations,
a single wait band per step/page, known-only boundaries, step-only wait links, exact
attempt navigation, reload, zoom/scroll, mobile focus and inspector/history layout.
No JavaScript errors or overflow. Assets, architecture, syntax and whitespace
checks passed. Evidence: `/tmp/loom-ux05h-validation/`. No backend changes or
paid provider calls. The persistent preview passed a separate read-only check
(`/tmp/loom-ux05h-preview.json`); its data was preserved. Only the disposable
qualification database and credentials were removed.

## 2026-09-26 — Restore flat execution timeline

Presentation revision on `c15fb1e`: removed step grouping and restored immediate
flat attempt/retry rows with queue/execution segments and the existing gate
approval-wait row. The inspector shows independent latest step waits from the
current page, with boundaries, duration, outcome and incomplete-coverage labels.
Off-page wait evidence is explicitly unavailable. Recording and paging contracts
are unchanged; the graph remains default above the inspector/history pair.

Validation: **88 dashboard component tests** and **19 PostgreSQL host tests**
passed. Focused Chromium checks passed flat visibility, exact attempt selection
through all tabs/reload, inspector wait evidence, zoom/scroll, mobile focus,
reconnect and geometry, with no JavaScript errors or page overflow. Assets built;
architecture, syntax and whitespace checks passed. Evidence:
`/tmp/loom-ux05g-validation/`. No paid provider calls or backend changes.
The refreshed persistent preview passed read-only Chromium inspection
(`/tmp/loom-ux05g-preview.json`); its database was preserved. Only the disposable
qualification database and credentials were removed.

## 2026-09-26 — UX-05 dependency waits and compact step groups

Worktree based on `66f992f`. Dependent steps retain their latest entry/exit of
`waiting_dependencies` in the authoritative workflow commit. Root steps are
excluded. Approval and dependency waits share a bounded recorder with independent
coverage versions. Attempt pages add `step_timings` for each represented step,
including its full retained-attempt count and independent latest wait evidence.
Rows, counts and cursor membership stay compatible; neither old nor latest retry
attempts acquire ownership of a step-level wait.

The optional timeline defaults to one compact summary per step. Colored segments
expand into individual attempt and latest-wait children. Partial retry groups
state shown versus retained counts. Open/legacy/reversed intervals remain
unmeasured; normal release, cancellation and observed recovery remain distinct.
Graph stays the default, above the existing inspector/history pair.

Validation:

- Native timing/paging: **7 passed on ETS; 13 passed on PostgreSQL**, including
  workflow, decision racing, recovery, continuation and retry checks. Cases cover
  root exclusion, repeated waits, atomic rollback, event pruning, codec round-trip,
  legacy coverage, clock anomalies, unchanged cursors and the same independent
  wait metadata accompanying both pages of a retry group.
- SDK: **24 passed on ETS; 24 passed on PostgreSQL**. Actual dependency release,
  cancellation and recovery preserve boundaries and matching event revisions.
  Gate dependency exit and approval entry share a boundary.
- Dashboard package: **88 passed**, including independent wait children, exact
  attempt spans, default collapsed groups and partial retry coverage.
- Affected PostgreSQL host suites: **19 passed** (execution timeline and navigation). Includes 44-attempt
  paging, exact evidence through tabs/reload, approval outcomes and authorization.

- Focused Chromium timeline suite: **passed**. Covers compact/expanded layout,
  disclosure persistence through polling and tabs, exact attempts, mobile focus for
  expanded/collapsed groups, reconnect, approval/dependency evidence and shared
  inspector/history geometry. No JavaScript errors or page overflow.
- Assets, formatting, architecture, JavaScript syntax and whitespace checks passed.

Browser checks initially exposed a seed-readiness race and an incorrect focus
expectation: the shared inspector pins its resolved current attempt for subsequent
links. The check now waits for approval evidence and verifies both expanded-attempt
and collapsed-summary focus; hidden children are explicitly excluded as targets.
The existing preview at `http://localhost:4115/loom` was restarted and passed a
separate read-only Chromium check: 1138px graph, compact timeline, visible
inspector/history and no browser errors. Its data was not seeded, reset or migrated.
Only the disposable qualification database and credentials were removed.
Evidence: `/tmp/loom-ux05e-validation/`, `/tmp/loom-ux05e-native-ets.log` and
`/tmp/loom-ux05e-preview.json`.
No paid providers or full PostgreSQL release gate were used. The new fields were
not separately qualified across two cold VMs. UX-05 remains in progress: model/tool
spans and child-run causality still require explicit producer contracts. See the
[dependency-wait contract](design/dashboard-timing-contract.md).

## 2026-09-26 — UX-05 latest approval-wait timing

Gate entry/exit boundaries now share the workflow transition's timestamp,
revision and atomic commit. `Loom.attempts/4` exposes the latest wait per gate,
including actual exit status and repeated/legacy coverage. Event pruning does
not remove this projection. The optional timeline draws only ordered recorded
intervals; open waits have no estimated duration. Graph remains the default,
with the existing full-width graph and lower inspector/history pair preserved.

Validation:

- Focused native timing/paging: **5 passed on ETS**; **11 passed on PostgreSQL**,
  including workflow, racing decision, recovery, continuation and retry fixtures.
  New timing cases cover rollback, event pruning, codec round-trip, repeated waits,
  unchanged reads, legacy starts, equal timestamps and clock reversal.
- SDK: **23 passed on ETS; 23 passed on PostgreSQL**, including actual approval,
  rejection, cancellation and replay preserving the original wait boundaries.
- Dashboard package: **86 passed**, including open/closed/legacy/reversed wait
  rendering and repeated-wait coverage.
- Affected PostgreSQL host suites: **28 passed, 1 excluded** (existing retention
  fixture gate). Gate inspection and tab changes preserve the recorded interval.
- Focused Chromium suite: **passed**, including graph zoom, exact selection,
  retained layout, mobile focus/reconnect and recorded approval waits. The browser
  fixture now waits for asynchronous gate entry before checking its start marker.
- Assets built; formatting, architecture, JavaScript syntax and whitespace checks
  passed. The persistent preview was restarted with its data retained and checked
  separately through read-only browser navigation.

Evidence: `/tmp/loom-ux05c-validation/` native/SDK/host logs, browser report and
screenshots; `/tmp/loom-ux05c-preview.json` is the read-only preview check.
Only the disposable qualification database is removed after verification. No
preview seed, reset or migration, model/provider calls, or full PostgreSQL release
gate was run. New timing fields were not separately tested across two cold VMs.

UX-05 remains in progress: dependency waits, model/tool spans and child-run
causality still require explicit producer contracts. See the
[approval-wait contract](design/dashboard-timing-contract.md).

## 2026-09-26 — UX-05 retained-attempt paging

The optional Execution timeline now reads `Loom.attempts/4`, backed by native
`attempt_list`, instead of the five-attempt snapshot tail. A bounded authorized
scan returns 40-row dashboard pages, stable definition/numeric-attempt ordering,
whole-history timing bounds and opaque cursors. Status/timing updates retain the
cursor; changed attempt membership requires explicit refresh. No partial snapshot
fallback is shown. Graph remains the default and the lower inspector/history
layout is preserved. Older selections are explicitly identified in the inspector.

Validation:

- Native paging test: **passed on ETS and PostgreSQL**, covering numeric ordering,
  forward/back pages, unattempted gates, timing bounds, projection allowlist,
  mutable status, retry insertion/removal, scan overflow, invalid input/cursors,
  cross-workflow/scope isolation and revoked read authority.
- SDK suite: **22 passed on ETS; 22 passed on PostgreSQL**.
- Dashboard package: **83 passed**.
- Affected PostgreSQL host suites: **27 passed, 1 excluded** (existing retention
  fixture gate). The retained-history fixture covers 44 attempts on one step,
  discovery and inspection beyond the latest five, a second page, exact target
  across tabs/reload/back paging, stale membership and explicit refresh.
- Focused Chromium timeline suite: **passed**, including default graph and zoom
  preservation, bar selection, exact target through five tabs/reload, timeline
  zoom/scroll, inspector/history alignment, mobile keyboard focus and reconnect.
- Assets built; architecture boundary and diff whitespace checks passed.
- Persistent preview restarted and verified separately through HTTP and read-only
  browser inspection; no preview database reset, migration or qualification seed.

Evidence is in `/tmp/loom-ux05b-validation/`: `native-postgres.log`,
`sdk-postgres.log`, `host-tests.log`, `dashboard-timeline-browser.json`, and desktop
and mobile screenshots. The initial many-concurrent-step host fixture exceeded the
example host's connection queue; the final fixture seeds retained records on a
quiescent run to test historical paging without changing production pool limits.
Only this task's disposable PostgreSQL fixture is removed after validation.
The full PostgreSQL release gate was not rerun.

**UX-05 remains in progress:** retained-attempt discovery is delivered; wait timing,
model/tool spans and child-run causality still need explicit producer contracts.
See the [paging contract](design/dashboard-timing-contract.md).

## 2026-09-26 — UX-05 first increment: Recorded-attempt timeline

Completed the [timing coverage audit](design/dashboard-timing-contract.md) and
added an optional `execution_view=timeline` beside the default Graph. The timeline
uses only the existing authorized snapshot: recorded queue/start/finish boundaries,
latest five attempts per step, separate retry rows and current untimed step states.
There are no per-row evidence reads or engine/storage changes. Omitted older
attempts and expired event history are explicit. Missing/open intervals have no
invented duration; reversed timestamps produce an unavailable interval warning.

Labels and bars select exact step/attempt targets in the existing lower inspector;
Run history stays on the right. Presentation links retain timeline mode, bounded
1×/2×/4×/8× zoom and local 40-row page, without replacing action targets. Graph
pan/zoom survives an in-place view switch. Mobile return focus follows the selected
timeline row. Recorded-boundary tooltips expose ISO timestamps with milliseconds.

Validation used disposable PostgreSQL fixture `loom-ux05-17d817fd9b`:

- Dashboard package suite: **83 passed**, including overlapping intervals, retries,
  uncertainty without a finish, approval/dependency waits, missing timestamps,
  zero-length real intervals, reversed clocks, omitted attempts, event truncation,
  a 1,024-step snapshot, bounded pages/zoom and navigation context.
- Affected host suites (`execution_timeline`, `run_tabs`, `approvals`, `navigation`):
  **25 passed, 1 excluded** by the existing retention fixture gate. Tested exact
  selection across tabs, preserved view/zoom, malformed query values, revoked reads,
  existing approval/confirmation behavior and workspace navigation.
- Focused Chromium timeline suite: **passed**, including label/bar drill-down,
  graph default and retained zoom, shared inspector/history, exact selection across
  five tabs/reload/reconnect, chart scroll on polling, 390 px keyboard focus return
  and no page overflow. Desktop and mobile screenshots were captured; desktop
  timeline visually inspected.
- The standard PostgreSQL browser harness now also runs the timeline suite;
  `--timeline-only` selects the focused check. Final focused run used this entry
  point. No new full dashboard/storage/release qualification is claimed.
- Assets rebuilt; architecture boundaries, script syntax, formatting and whitespace
  checks passed. Persistent preview testing remained read-only.

Evidence: `/tmp/loom-ux05-validation/dashboard-timeline-browser.json`,
`dashboard-timeline-desktop.png`, and `dashboard-timeline-mobile.png` in the same
directory. Preview: `http://localhost:4115/loom`.

**UX-05 remains in progress.** This is a snapshot attempt view, not full-history
tracing. Discovering omitted attempts needs an authorized public paging contract;
wait spans, model/tool spans and child-run relationships need further producer
contracts. The default remains Graph until the complete coverage criteria are met.

## 2026-09-26 — UX-04: Columns, saved views and stable Runs

Implemented a bounded optional column catalog with the host `run_columns/1`
allowlist; required run identity/status remain visible. Named views are local to
the browser and namespaced by host/base, instance, authorized scope and actor.
Only collection view, search/status, fixed UTC range and columns are stored.
Copied links add the current workspace but exclude receipts, commands, authority
and page cursors. Detail/back navigation retains the originating page and columns.

All-runs polling retains row identity and position, updates matching summaries,
and replaces rows missing from the current bounded page with content-free
placeholders. The existing Refresh button indicates changed membership; refresh
adopts the current rows and cursor. Totals remain current. Unconfirmed bulk targets
with changed revisions or lost eligibility are visibly removed; prepared commands
remain frozen. The full-width UX-03 graph and inspector/history pair are unchanged.

Validation used disposable PostgreSQL fixture `loom-ux04-2274fac3f4`; no mutation tests ran
against the persistent preview.

- `mix test` in `packages/loom_dashboard`: **76 passed**.
- Initial affected host suites (`run_collection`, `runs_views`, `bulk`, `run_tabs`):
  **27 passed**, including new-arrival holding, safe placeholders, stale selection,
  portable-field/scope validation, no-optional-column links and bounded pagination.
- Expanded host suites added `dashboard` and `navigation`: **75 passed**, one old
  exact-URL assertion failed because column choices now travel with the link, and
  one retention test was excluded by its existing fixture gate. Updated that
  expectation and reran `navigation_test.exs`: **13 passed**. No remaining failure.
- Full `scripts/dashboard_postgres_browser.py` / `check_dashboard_browser.cjs`:
  **passed**, Chromium 152.0.7977.82. Covers saved-view reload/apply/copy, workspace
  isolation, malformed local storage, desktop/mobile layout, a real new run while
  keyboard focus and row position stay fixed, and existing action/receipt,
  artifact, run-tab, graph, history and reconnect journeys.
- The first browser pass caught excess vertical space from a new-results banner.
  Moved the notice into Refresh and restored compact rows; the corrected suite
  passes the first-five-rows-at-1440×900 check and 390 px layouts.
- Read-only managed preview check: **passed**. Graph width 1,138 px; lower panes
  621 px and 497 px with aligned tops. Run history remains visible on the right;
  no separate History tab or browser errors. Desktop chooser and mobile screenshots
  visually inspected. Final CSS keeps live rows and placeholders at 60 px minimum.
- Assets rebuilt; formatting, browser script syntax, `git diff --check` and
  `scripts/check_architecture.py` passed. Source hooks, packaged hooks and host
  hook registration include `LoomRuns`. No new storage/release qualification claimed.

Evidence: `/tmp/loom-ux04-validation/dashboard-browser.json`, browser screenshots
in that directory, `/tmp/loom-ux04-preview-options.png` and
`/tmp/loom-ux04-preview-detail.png`. Managed preview remains
`http://localhost:4115/loom`, backed by its retained PostgreSQL database.

Limits: creation ranges are fixed (Latest 24 hours advances them); metadata is the
public summary catalog, not arbitrary payload fields; saved views are browser-local,
not shared/team-owned; search/sort remain those of the public query contract.

## 2026-09-26 — UX-03 correction: Graph above inspector and history

Latest user feedback supersedes the full-width inspector/collapsed-history trial.
Restored the original horizontal graph proportions and width-based fit (100% for
the three-step desktop fixture). Below the graph, the selected step/attempt is on
the left and visible Run history is on the right, using the prior 1.25:1 grid.
There is no separate History tab or collapsed history wrapper. The lower panes
stack on narrow screens. Graph selection changes the left pane's step.

- Dashboard package suite: **73 passed**.
- Read-only managed-preview browser check: **passed**, with a 1,140 px graph,
  621 px inspector and 497 px history at a 1,440 px viewport. Checked aligned lower
  panes, graph scale, draft/accept selection, legacy History links, 390 px layout
  and keyboard focus restoration. No browser errors.
- Screenshot `/tmp/loom-restored-graph-history.png` visually inspected.
- Source assets rebuilt; formatting, browser-script syntax and whitespace checked.
  No new full milestone qualification is claimed for this presentation correction.
- Preview restarted through `loom-dashboard-preview-4115.service`, retaining its
  PostgreSQL database. Current ownership recorded in
  `/tmp/loom-dashboard-current-preview.json`.

## 2026-09-26 — UX-03 correction: Inspection space and secondary history

User review rejected the forced graph/inspector split: it reduced useful evidence
space despite passing the original layout checks. Restored the horizontal graph
above a full-width inspector with normal document scrolling. Removed the divider
and fixed-height inner pane. History is now a collapsed **Run history** section
under Execution, leaving five top-level tabs. New-update and failure links open
that section; old `tab=history` and numbered event bookmarks remain supported.

Updated the design direction, implementation plan, user guide, hook instructions
and existing browser assertions to this corrected acceptance scope. The prior
milestone report below qualifies the original candidate, not this revised layout.

- Dashboard package tests: **73 passed**.
- Host tab/navigation/confirmation suite: **18 passed**, isolated PostgreSQL fixture
  under `/tmp/loom-ux03-correction-validation/`.
- Read-only preview browser check: **passed** for five tabs, full-width graph and
  inspector (both 1,140 px at a 1,440 px viewport), history disclosure persistence,
  legacy History bookmarks and no page overflow at 390 px. Screenshot:
  `/tmp/loom-corrected-inspector.png`, visually inspected.
- The broader browser rerun passed the revised detail, history, approval, recovery,
  retry and usage journeys, then timed out reconnecting during bulk actions after
  the fixture server received SIGTERM. The preview received SIGTERM at the same
  timestamp. This rerun is **not** recorded as a full browser pass.

## 2026-09-26 — UX-03: Run tabs and split investigation

Implemented the first milestone's final layout slice in the
[dashboard UX plan](design/dashboard-implementation-plan.md). Run identity and
permitted actions share a compact header above Execution, Logs, Output, Decisions,
Usage and History. Execution has a vertical dependency graph beside the exact
selected step/attempt inspector. The divider supports pointer dragging and
keyboard resizing; mobile uses one pane with explicit return and focus restoration.

The existing activity renderer lives only in Logs. Exact attempts and list context
survive tab links, while input/recovery evidence, output/evaluation/artifacts,
approval reviews, accounting and event history retain their existing contracts.
Read-only hosts and unavailable selections have specific empty states. Known
legacy evidence fragments resolve to their owning tab; numbered event fragments
also select the containing history page. Evaluation quality is not workflow status.

Mounted panels preserve disclosures, graph pan/zoom, split width and inspector
scroll through tab changes and polling. New workflow revisions link to History;
paused activity stays frozen with a separate unread indication. These are local
presentation affordances, not a durable read-state or whole-run activity query.
Detail reads remain the existing bounded SDK reads; selective loading of inactive
**detail** panels is not part of this slice. Hosts must register the new `LoomRun`
hook alongside `LoomGraph` and `LoomActivity`; packaged assets and the example host
were rebuilt together.

Validation uses synthetic operations and isolated PostgreSQL, with no model
providers or mutations to the persistent user preview. Scoped fixture:
`loom-ux03-86e49ca6af`; evidence directory `/tmp/loom-ux03-validation/`.

- Complete dashboard package suite: **73 passed**.
- Scoped host navigation/dashboard/approvals/inspection/reports/artifacts/tab suite:
  **74 passed, 2 retention-specific tests excluded**. Final focused tab suite,
  including numbered legacy event links: **5 passed**.
- Full browser suite: **passed**, Chrome **152.0.7977.82**, including desktop
  split/scroll/zoom persistence, mobile focus and overflow, legacy artifact links,
  unread workflow/activity updates, approvals/recovery/retries and administrative
  controls. `dashboard-execution-split.png` (1440 × 900) and
  `dashboard-execution-mobile.png` (390 px) were visually inspected.
- Required first-milestone gate:
  `CHROMIUM_PATH=/opt/google/chrome/chrome ERL_FLAGS='+S 4:4' python3 scripts/check_postgres_dashboard.py --output /tmp/loom-ux03-milestone`
  **passed all 36 stages**, including lifecycle, recovery, retries, repair,
  recurring schedules, production release boot, fresh-database browser run and
  independent Git consumer with packaged CSS and all three hooks. Full host suite:
  **154 passed, 2 retention-specific tests excluded**; retention suite:
  **2 passed, 154 excluded**. The gate removed its disposable database project.
  Candidate source SHA-256:
  `f34f075cafd60f7ef9174998fb9aae07f98ac56c5a8636f81e52422e45458f70`.
  Report: `/tmp/loom-ux03-milestone/report.json`.
- Architecture boundaries, packaged asset build, formatting and patch whitespace:
  **passed**.

Browser iteration caught excessive split height at 1440 × 900; the split and
vertical graph were compacted. The browser harness now waits for acknowledged
mobile pane transitions before focusing a disclosure. Delayed navigation focus
also respects subsequent user interaction. Existing tests navigate the owning
view before using its controls and explicitly select the new attempt after retry,
verifying that a pinned older attempt is not silently replaced.
Assertions for authorization, exact artifact identity, recovery, retries,
confirmation, disclosure persistence and mobile overflow remain in place.

The scoped fixture was removed and its temporary credentials deleted. The owned
preview at `http://localhost:4115/loom` was restarted with its existing persistent
PostgreSQL database and seeding disabled. Read-only browser navigation verified
all six tabs and a connected LiveView with no browser errors. Source fingerprint
still matched the passing milestone report after documentation updates.

## 2026-09-26 — UX-02: Investigation context and truthful summaries

Implemented the navigation/timing slice of the [dashboard UX plan](design/dashboard-implementation-plan.md).
Run links carry bounded, allowlisted `list_` context (workspace, view, creation
range, search, status and pagination), without commands or arbitrary return URLs.
Back links restore the cohort after exact-attempt selection, filtering and reload.
Cross-workspace context is discarded; malformed step/attempt identities no longer
silently fall back to another selection. Cursor errors remain visible and First
page preserves the cohort.

Presentation-only LiveView patches retain the exact reviewed/prepared command for
the same authority/run/step/bound attempt. Changed targets clear it; submit still
rechecks authority and revision. Tests cover stale review, workspace revocation,
and a simulated lost acknowledgement followed by an idempotent replay with one
decision event. A reload does not persist an unsubmitted confirmation.

Created and total elapsed are distinguished from selected-attempt execution and
queue wait; missing measurements remain unknown. Failed-run summaries read at
most the latest 50 authorized workflow events for a recorded stop reason, or
explicitly report unavailable evidence. A deadline fixture verifies that this
reason is independent of the selected history page. No engine/schema changes.

The normalized `tab` URL and command-retention foundation is implemented and
covered. **The six visible run tabs and split inspector remain UX-03**; current
panels are not partitioned yet. This slice does not qualify that later layout.

Validation used a uniquely named disposable PostgreSQL Compose fixture, synthetic
operations and no model providers. Evidence is under `/tmp/loom-ux02-validation/`.

- Package navigation/context/actions/approvals/evidence tests: **24 passed**,
  including bounded/malformed context, UTF-8 search preservation, explicit tab
  normalization, exact action targets, unknown timing and failure wording.
- Scoped host suite (`navigation`, `dashboard`, `approvals`, `inspection`,
  `runs_views`): **66 passed, 2 retention-specific tests excluded**. Final focused
  navigation suite, including the added deadline fixture: **13 passed**.
- Full browser suite: **passed**, Chrome **152.0.7977.82**, including filtered
  list → exact attempt → log filter → reload → return → browser Back, existing
  approvals/recovery/retry/admin controls, keyboard flows and mobile checks.
  `dashboard-run-context.png` was visually inspected.
- Browser harness now waits for all three seeded workspaces before freezing the
  initial creation range; this fixes a fixture startup race found during validation.
  URL assertions were updated to allow the deliberate context/tab parameters.
- Architectural boundaries, Elixir formatting, JavaScript/Python syntax and
  `git diff --check`: passed. No asset source changed and no rebuild was needed.

The existing preview at `http://localhost:4115/loom` was refreshed with the working
tree after validation, retaining its PostgreSQL database and disabling seeding.
No release/scale qualification or push to main is claimed for this slice.

## 2026-09-26 — UX-01: Runs views and selective loading

Implemented the first slice of the [dashboard UX plan](design/dashboard-implementation-plan.md):
All runs, Metrics, Usage and Execution collection views; compact summary/filter
layout; selected-view projections; and scope labels for cohort versus instance/host
data. The table's creation timestamp is now labeled Created. Needs attention
explicitly describes its current approvals-only coverage.

Receipt-only URLs open the owning view. Explicit view selection, collection
filters and pending control identities survive tab switches. Hidden control
loaders run only for retained drafts, selections, commands or receipt bookmarks;
authorization is still rechecked. Run-detail URLs do not acquire collection view
parameters. No engine, storage schema or execution semantics changed.

Validation used a uniquely named disposable Docker Compose PostgreSQL instance
from `examples/postgres/compose.yaml`, existing dashboard test migrations, synthetic
operations and no model providers. Persistent preview databases/processes were not
changed. Evidence is under `/tmp/loom-ux01-validation/` for this session.

- Dashboard package `mix test test/cohort_test.exs test/navigation_test.exs`:
  **13 passed**. Asset generation with `npm run build` passed.
- Host `MIX_ENV=test mix test` for `runs_views_test.exs`, `dashboard_test.exs`,
  `capacity_test.exs`, `outstanding_capacity_test.exs`, `budget_test.exs`,
  `bulk_test.exs` and `navigation_test.exs`: 95 passed, two obsolete navigation
  expectations failed, one retention test excluded. After correcting those
  expectations, a fresh-fixture rerun of `navigation_test.exs`,
  `runs_views_test.exs` and `dashboard_test.exs:675` passed **11 tests** (36 excluded
  by the focused selection). This resolves both failures; the complete host suite
  was not rerun. Logs: `host-suite-initial.log`, `host-tests.log`.
- New host cases trace actual SDK calls to verify no eager execution/usage/history,
  inventory, telemetry or limit queries on an ordinary All runs refresh. They also
  exercise old receipt links, explicit view precedence, filter preservation,
  unchanged reviewed command identity across tabs and invalidation on scope change.
- `scripts/dashboard_postgres_browser.py` with the task-owned browser database and
  Chrome 152.0.7977.82: **passed**, including the existing approval, recovery,
  bulk, capacity, budget, artifact, schedule and reconnect journeys. Updated tests
  navigate to each relocated panel rather than dropping its assertions.
  `dashboard-browser.json` records the checks; `dashboard-*.png` holds captures.
- Browser acceptance: first five populated rows entirely visible at **1440 × 900**;
  all four views have no page horizontal overflow at **390 × 844**. The default
  Runs screenshot was also inspected visually.
- Elixir formatting, JavaScript syntax, architecture boundaries and
  `git diff --check` passed. Source CSS and packaged CSS are updated together.

This qualifies UX-01 within the existing fixture profile. It does not complete
UX-02/03, add a timeline or broader attention inbox, deploy the shared service,
requalify storage/scale, or update a persistent preview.

## 2026-09-24 — PG-8 step 1: legacy tooling isolated

Frozen synthetic legacy fixtures were generated in an isolated checkout of
`75e30560f143f8fb9947a4a4ea5e4ba64604200f` using the unchanged schema-9 exporter.
The corpus retains 23 variants, trusted manifest/file hashes, native source
comparison snapshots and public test authority. No live preview data was read.

The offline importer now starts driver dependencies without loading Mnesia.
`check_frozen_legacy_import.py` passed in an isolated OTP view where the Mnesia
module and application are unavailable: schema setup, stage/project/replay,
semantic and host verification, activation/replay and pre-execution abort.
The migration fixture covers 2 instances, 273 source rows and 30 public views.
All 21 command steps and owned database cleanup passed on source fingerprint
`dd8059872680c8c4e3588ba48fa4723ef530e86add8e3c2c3850e943f08dc3be`.
Evidence: `/tmp/loom-pg8-step1-import-2/report.json`.
Python syntax, architecture and whitespace checks passed. Preview PID 2843380
and its manifest are unchanged, and port 4115 returns HTTP 200.

[PG-8 step 2](pg8-mnesia-removal.md) converts the historical target-side harnesses
and other legacy-backed tests. Runtime Mnesia modules/dependencies still exist;
this is not full PG-8 completion. PG-6 long workload tiers remain deferred.

## 2026-09-24 — PG-7 complete; selected preview uses PostgreSQL

Step 4 switched `http://localhost:4115/loom` to PostgreSQL, PID 2843380, on source
`48a0c215271141ed31927c2d25ea4c09c12ff58a` (fingerprint
`0e677d46c867cad3099d18edce3766d75d0224442cfe145561092679c9a5dc90`).
The actual running host passed SDK backend/schema/authority assertions, exact
smoke workflow/report/approval replay, all eight durable-table comparisons and
desktop/mobile browser checks. Its downloaded report is byte-identical to step 3;
Mnesia is stopped, seeding is disabled and only runtime credentials reach the host.

Evidence: `/tmp/loom-pg7-step4-mw67n8uo/report.json`, associated SDK/browser JSON,
screenshots and logs. The non-secret manifest is
`/tmp/loom-dashboard-current-preview.json`. Original PID 101027 stopped gracefully;
its Mnesia data and logs remain in `/tmp/loom-dashboard-preview-vxtyanje`.
No legacy data was imported. The new process remains running after cutover.

PG-7 is complete; [the rollout checkpoint](pg7-fresh-rollout.md) records operations,
launch/restart commands and recovery direction. PG-8 is next. PG-6 long workload
qualification remains deferred. No runtime changes or additional broad test suite
were needed for this cutover of the exact step 3 candidate.

## 2026-09-24 — PG-6 functional/operating qualification passed; PG-7 prioritized

The complete PostgreSQL functional release runner and all nine persistent operating
scenarios passed on the same unchanged candidate:
`9bd790a4d015095f47334e9991359fcc041cdc67d27e4c83caa3deb59afe0a8a`.
Evidence: `/tmp/loom-pg6-schema9-release-2/report.json` and
`/tmp/loom-pg6-schema9-operations-2/report.json`. All seven functional child gates,
packaged consumers/releases, browser checks and owned database/disk cleanup passed.
The corrected nine-entry embedded migration manifest was included in this run.

The user asked to move on to PG-7 because PG-6 was taking too long. The fixed long
load/soak qualification is deferred, not passed; PG-6 remains open. Its pending
cache and freshness-display proposals remain unapplied. The
[PG-7 rollout preparation](pg7-fresh-rollout.md) records the fresh database, stable
approval authority, preview switch and smoke/restart/replay work. The inspected
preview still uses Mnesia at port 4115; no live cutover or legacy-data import was
performed during this checkpoint.


## 2026-09-24 — PG-6 schema 9 and explicit collection bounds

Schema 9 compact workflow/attempt query projections and explicit opt-in collection
bounds are implemented locally. The user approved larger-cohort limits with resource
validation. Defaults remain 10,000; configured workflow, attempt and step bounds
accept up to 200,000. SQL reads check a 64 MiB transfer ceiling before decoding;
a temporary query worker bounds heap lifetime and cancels on caller death.

`/tmp/loom-pg6-schema9-engine-4/report.json` passed on fingerprint
`9441876b2a7a34e2485a3c4256306cfb93c31ce47d12363d169fa9007c7dd5a8`:
foundation 4, store 8, engine 2, cold-VM 1, payload/collection 5 and native SQL 188
tests; SDK 39 passed and 2 backend-specific skips. Native coverage created 184
PostgreSQL instances. The fixture observed exactly one dropped store COMMIT reply
and three held engine replies, and cleanup passed. This includes schema-8-to-9
upgrade, old-row fallback, rollback and existing authorization/query parity tests.
Dashboard component/configuration checks separately passed 65 tests. The expanded
projection/protocol/worker unit run passed 19 tests, including cancellation when
the caller dies and heap exhaustion returning `unavailable`. The SQL transfer
ceiling test then passed with the full store suite in
`/tmp/loom-pg6-resource-store-2/report.json`: 17 maximum-sized invalid projection
payloads were rejected before decoding, and the fixture transaction rolled back.
The previous resource-store run passed its assertions but was rejected by the
source-fingerprint check because an Elixir fixture was formatted during the run;
that failed report is retained.

The 1k/eight-viewer/20-second development run in
`/tmp/loom-pg6-schema9-load-3` measured list/history p95 289/105 ms but **failed**
the detail-viewer patch-count gate. No one-hour or larger-tier qualification is
claimed. The decoding cache and last-successful-read display remain unapplied,
pending the separate approval described in the
[proposal](pg6-query-projection-proposal.md). The consolidated `/tmp/loom-pg6-schema9-release-1` then passed dashboard,
engine, effects, outbox, remote and coding gates but **failed** the embedded package
fixture: its exact migration manifest still expected eight entries. Both packaged
manifest assertions now explicitly include schema 9. The report retains that
failure and successful cleanup.

The revised projection codec stores the digest portion of ordinary engine IDs as
bytes, reducing a representative 598-byte workflow projection to 460 bytes. It
preserves arbitrary binary identifiers and reads the earlier positional format.
The isolated projection suite passed nine tests; the revised consolidated native
contract run passed 24. The fixed 64 MiB SQL transfer ceiling remains unchanged.
The D4 PostgreSQL path also now explicitly enables the original 1,000,000-microunit
budget. All final gates must still pass on the unchanged final candidate.


## 2026-09-24 — PG-6 operating drills and initial load probes

The persistent SSD-backed operating runner passed all nine scenarios and cleanup:
logical/physical restore, backup corruption rejection, PITR, exact retained evidence
and repeat reopen/replay, persistent transaction/engine uncertainty drills, pool and
server connection exhaustion, lock timeout and primary SIGKILL recovery. Evidence:
`/tmp/loom-pg6-operations-dev-5/report.json`; source fingerprint
`8a066b1447daac4c0095e698bf8f77de43e86824f68d397f0599696cacb38a7f`.
The operating suite also passed the new batched scope checks and batched session
configuration. Architecture, whitespace, Python syntax and JavaScript syntax checks
passed. [Operating runbook](postgres-operations.md).

A 20-run, zero-viewer development load probe passed on that same fingerprint,
including restart readiness, measured-cohort logical restore and owned cleanup:
`/tmp/loom-pg6-load-dev-5/report.json`. Its `qualification: false` is intentional;
this is not a fixed-tier or 60-minute acceptance run.

The earlier 1,000-run probe failed list/history latency limits (4,108/2,093 ms p95),
although all 80 offered workflows completed and scoped counts/cost reconciled.
Automatic approval review blocked the proposed additive schema-9 compact query
projections pending explicit authorization. The proposal is reviewable in
[PG-6 query projection proposal](pg6-query-projection-proposal.md); no schema-9
migration has been applied. Larger retained cohorts, full browser/load acceptance
and the final unchanged-candidate matrix remain open. No preview/database default
was switched, and no Mnesia test data was transferred.

## 2026-09-24 — PG-6.1 functional runner; final rerun deferred

Implemented the consolidated seven-gate PostgreSQL release runner, SQL coding
suite and packaged recovery, fresh SQL dashboard package consumer and interruption
cleanup. Corrected qualification races in crash recovery, package readiness and
five host worker fixtures. A targeted SQL test held the worker for 5.5 seconds and
passed single-flight/authority checks with cleanup.

The second consolidated attempt passed engine/SDK, effects, outbox, remote host,
coding and embedded gates, then found the dashboard package readiness race. The
third attempt passed the corrected package and browser checks, then passed 137/138
host tests and exposed the worker fixture timer. The fourth attempt passed the
complete corrected dashboard gate, along with native build/xref, 15 native contract
tests, formatting, architecture and 63 component tests.

At the user's request to move on, the fourth run was interrupted during the engine
repeat. **No complete final same-candidate pass is claimed.** Earlier passing gates
remain development evidence; the final consolidated rerun is deferred to PG-6.5.
Reports are retained at `/tmp/loom-pg6-release-2/`, `-3/` and `-4/`; details and
remaining checkpoints are in [PG-6 qualification](pg6-release-qualification.md).
No production runtime source, database defaults or live preview were changed.

## 2026-09-24 — PG-5 closed under the fresh-database scope

The user clarified: existing Mnesia contents are disposable test data; data transfer
is not required, and the objective is to use PostgreSQL. The user then asked to
finish PG-5 before proceeding with runtime/default changes. The preview-clone
migration requirement is therefore waived, and **PG-5 is complete for this revised
scope**. The earlier failed preview checkpoint remains a failed diagnostic; no
legacy-data preservation or successful live migration is claimed.

The implementation at `91f13f8` already qualifies the full dashboard migration
fixture: export, resumable staging/projection, engine and host authority checks,
public-view equality, atomic activation, interrupted/lost-commit recovery, two
fresh host restarts, and pre-execution abort/source restore. Existing evidence is
**23 migration scenarios, 24 projection scenarios, 19 semantic scenarios, 8 store
tests and 267 native tests**, with the source digest recorded below and in the
[PG-5 closure record](pg5-migration-rehearsal.md).

This change updates documentation and phase acceptance only. Application source
remains identical to the qualified candidate; no full-suite rerun is claimed.
Next-phase runtime work was set aside, and the live preview was not changed.
PG-6 full PostgreSQL qualification is next, followed by fresh-database rollout and
PG-8 Mnesia runtime removal. No original-key recovery, preview-data reconciliation,
or further legacy import is required for this deployment.

## 2026-09-24 — PG-5 retained preview checkpoint: rejected, not closed

Located the existing port-4115 preview through its current-preview manifest and
inspected its retained pre-schema-9 backup without changing the running deployment.
A private fallback clone restored **654 rows**, upgraded schema 8 to 9, and
preserved every non-schema row. Export and bundle verification passed; both
schedules were paused without pending occurrences.

Two disposable PostgreSQL attempts staged the export; the diagnostic rerun passed
all projection phases through schedule commands, then rejected the first occurrence
chunk. Independent inventory found **55 occurrence receipts referencing 55 missing
workflows**, consistent with the documented recurring-demo cleanup. SQL correctly
refused those references. The checkpoint also has **four approval events but no
persisted signing key**; independent current/original authority has not been supplied.
No final verification, activation, target startup or rollback rehearsal was claimed.

Evidence: `/tmp/loom-pg5-preview-readiness/sql-report.json`,
`backup-inventory.json` and `reference-inventory.json`. Original backup SHA-256
`946e764873f7deaf8e28025ef38bef3f521648114dfbc0d21471c63ceef415c4`
remained unchanged. Both disposable SQL targets were cleaned up. Application source
is unchanged from `91f13f8`; no new full-suite qualification was needed or claimed.

PG-5 now needs a complete checkpoint or reviewed historical-data reconciliation,
plus the original signing authority and current authority snapshot, before the
preview completion gate can pass. See the
[preview findings and next steps](pg5-migration-rehearsal.md#retained-preview-checkpoint-blocked).

## 2026-09-24 — PG-5 final verification, activation and migration rehearsal

The offline dashboard adapter now transfers host receipts/fences, drafts,
submissions and original signing authority; verifies current authority and signed
evidence; compares source/target public views; and activates every imported
instance atomically. Interrupted activation, lost COMMIT replies and pre-execution
abort have explicit recovery paths. Runtime grants protect activation metadata,
and imported dashboard startup restores original authority before engine ownership.

`/tmp/loom-pg5-migration-15/report.json` passed **23 scenarios** with **273 archive
rows across two instances** and **30 public views**. This includes a killed
activation VM, a lost confirmed COMMIT reply, concurrent first activation and
replay, source restore after abort, two actual SQL host restarts, missing-key startup
refusal, direct runtime SQL denial, and checksum-valid forged-signature/enabled-
schedule sources rejected after successful projection. The frozen source remained
unchanged and all disposable resources were cleaned up.

`/tmp/loom-pg5-completion-store-1/report.json` passed all **8 store tests** under
the restricted grants. Both reports bind source SHA-256
`da3ab7230d9f69c3de02565227eb536289b04ab5eac3d1fa29cd4de69386d916`.
Staging/projection regression also passed all **24 scenarios** in
`/tmp/loom-pg5-completion-projection-3/report.json` on the same source, including
two killed writers and two withheld confirmed COMMIT replies.
Semantic regression passed all **19 scenarios** (including fourteen checksum-valid
corruptions) in `/tmp/loom-pg5-completion-semantics-3/report.json`, also on the
same unchanged source. All four gate reports include successful cleanup.
The native suite passed **267 tests**; architecture, warnings-as-errors Erlang
compilation, Python syntax and whitespace checks passed. Core SQL schema remains 8.
No live deployment or paid calls ran; the combined release suite was not rerun.

PG-5 remains open only for the selected preview-clone rehearsal and any host
adapter work its actual inventory requires. The deployment/backup and independent
current authority/key references have not been supplied. See the
[migration runbook and supported limits](pg5-migration-rehearsal.md). PG-6 through
PG-8 remain separate work.

## 2026-09-24 — PG-5 read-only engine semantic preflight

The offline importer now verifies projected records and retained engine semantics
in bounded read-only SQL transactions. Identity, graph, protocol/result bindings,
retry evidence, reports, controls, schedules, counters and original import receipt
bindings are checked without starting an owner, invoking host policy or activating
the target. Passing preflight remains diagnostic: host authentication/current
authority, public-view comparison and the final atomic activation gate are pending.

`/tmp/loom-pg5-semantics-4/report.json` passed all **19 scenarios** with **154 core
records across two instances**, one original import receipt and four host migration
obligations. Fourteen checksum-valid semantic corruptions were rejected after
successful projection. Concurrent fresh-VM verification changed no native/staging
table fingerprints; rejected verification also left the target unchanged. Missing
required controls and superseded attempts without retry evidence were rejected.
Ownership stayed blocked and activation remained false.

`/tmp/loom-pg5-semantics-projection-regression-2/report.json` passed all **24 staging
and projection scenarios**, including two killed writers and two withheld confirmed
COMMIT replies. Both reports match unchanged source SHA-256
`f8f03aeb81a2b2db6dbdd2c1fd262d9b3f9da1dc9f26311eab33ea97d460df7f`.
Foundation checks, native build, codec regression, source/fixture/container cleanup,
Erlang warnings-as-errors compilation, Python syntax, architecture and whitespace
checks passed. Core SQL schema remains 8; shipped application code is unchanged.
No live deployment or paid calls ran. The full combined release suite was not rerun.

PG-5 remains open for checked host-state migration and signature/authority
verification, public-view comparison, atomic activation and migration/rollback
rehearsal. See the [preflight checkpoint](pg5-engine-preflight.md).

## 2026-09-24 — PG-5 inactive native SQL projection

The offline importer now projects all twelve schema-9 logical record families and
sequence counters into inactive native SQL storage. Bounded phase/chunk transactions
commit parents, collection children, correction-reference indexes and receipts
together; replay checks exact retained values without overwriting conflicts.
Only trusted native and fixed pinned-dashboard vocabulary is loaded, with no host
callbacks, Mnesia startup, execution ownership or activation.

`/tmp/loom-pg5-projection-6/report.json` passed on source SHA-256
`6221bbe96bf782ca16a7d5dda96c0a666499320af333f68c1c7b929e07b82542`.
Foundation (4 tests), native build, codec checks and all **24 staging/projection
scenarios** passed with **201 archive rows across 2 instances**. Exact native
record comparison against the original backup covered all twelve logical families,
2,100 retained history entries, split attempt fields, receipt bytes, counters,
derived indexes, paused schedules and uncertain reservations. Two killed-writer
transactions and two lost confirmed COMMIT replies recovered without duplication.
Orphan/unknown-atom/oversized sources and changed native fields/extra children were
rejected; execution ownership remained blocked. Source hashes and cleanup passed.

Architecture, Erlang warnings-as-errors compilation, Python syntax and whitespace
checks passed. Core SQL schema remains 8. No live deployment was accessed and no
paid calls ran. The full combined release suite was not rerun. Complete semantic
and signature/authority validation, host-state migration, read-only public-view
comparison, explicit atomic activation and rollback rehearsal remain PG-5 work.

See the [projection checkpoint](pg5-native-projection.md).

## 2026-09-24 — PG-5 resumable inactive-target archive staging

The standalone PostgreSQL administration tool explicitly installs a private staging
schema, binds an immutable verified export to a fresh target, and registers all
source instances as `importing`. Bounded archive rows and chunk receipts commit
atomically; stable-identity replay checks retained bytes. Native workflow ownership
remains blocked throughout partial and complete staging. No workflow projections
or activation are exposed by this checkpoint.

`/tmp/loom-pg5-staging-6/report.json` passed on source SHA-256
`03d2d9e2cf8d949dde6b69c4b3b59e1c65dd1c7597bcfd2d9f1bdd8182be0e22`: four foundation tests,
native build and 13 staging scenarios. All 190 source rows from two instances were
preserved exactly. A VM kill inside a chunk and one withheld confirmed COMMIT reply
qualified rollback and replay. Concurrent registration/replay, runtime access,
nonempty target and conflict rejection, private grants, schema drift and corruption
checks passed. Original source hashes and fixture/container cleanup passed.
Static compilation, syntax, architecture and whitespace checks passed too.

Native SQL projections, complete relationship/public-view verification, checked
host-state migration, atomic activation and rollback rehearsal remain PG-5 work.
The full release suite was not rerun here; no live deployment was accessed.
See the [checkpoint record](pg5-archive-staging.md).

## 2026-09-24 — PG-5 pinned legacy export checkpoint

The standalone OTP 29 exporter reads a trusted full scoped Mnesia schema-9 backup
without starting Mnesia or loading Loom. Bounded lossless chunks and a sealed,
checksummed manifest retain physical definitions, logical/scope inventory,
counters and host-state migration obligations. An independent Python verifier
checks archive integrity and duplicate keys without creating atoms or executing
native terms. It explicitly reports that activation is not ready.

`/tmp/loom-pg5-export-4/report.json` passed on source SHA-256
`574fe70603187a6b0c39f85afed8c041260103ddf1a63777742a5def42649a59`. The real fixture's
190 rows, 11 table definitions, two instances and four host migration obligations
round-tripped exactly. Lossless large/binary/atom values, deterministic replay,
malformed sources, incomplete/corrupt bundles and duplicate-key rejection passed.
Architecture, syntax and whitespace checks also passed. Private temporary backup
fixtures were removed; no live deployment was accessed. See the
[checkpoint record](pg5-offline-export.md) for boundaries and reproduction.

PG-5 remains open for resumable inactive-target SQL import, full relationship and
projection verification, checked host migration, activation and rollback rehearsal.
The full combined release suite was not rerun for this tooling checkpoint.

## 2026-09-24 — PG-4 embedded host and consumer qualification

The two-instance embedded host now defaults to PostgreSQL for durable execution.
Both instances share a supervised finite pool; pool loss or loss of either owner
stops the host and requires explicit restart. ETS tests and explicit legacy
Mnesia configuration remain available during the staged transition.

`/tmp/loom-pg4-embedded-2/report.json` passed on source SHA-256
`ecdea5fda65ec63b561a9803cf1ecdbb47f53b7de883807c1af6ea16009b71aa`: four foundation tests,
missing-schema/runtime-DDL and three loss/reopen scenarios, two fresh PostgreSQL
package consumer tests, and four production release boots. The crash/recovery
pair preserves submission receipts, completed attempts and approval evidence;
recovered runs remain suspended until explicit continuation. The Git consumer's
source snapshot was removed before release build. Mnesia stayed stopped and
coding applications were absent. Source and container cleanup checks passed.

Legacy package compatibility passed separately (two ETS consumer tests and two
Mnesia release boots), as did the default host test, formatting, syntax and
architecture checks. This completes the remaining PG-4 example integration;
PG-5 offline migration is next. The full combined release suite and SQL restore/
performance gates were not rerun here. See the [checkpoint record](pg4-embedded-host.md).

## 2026-09-24 — PG-3 complete: engine/SDK PostgreSQL parity

Schema 7 separates accumulated task histories and workflow command receipts, and
splits oversized attempt result fields without dropping input, results or frozen
retry certificates. All native records hydrate in a coherent snapshot; old inline
rows remain readable. Atomic rollback, cross-instance isolation, unchanged-child
writes, reopen, corruption and cascade cleanup are covered. Control operational
failures conservatively retain unknown durability after possible earlier commits.
The final audit inventories all **36** native transaction sites.

Source SHA-256 **`37476540adc81a5ef39ff151d87ef99ad714b91aebfb6fb89bd9b77746d072f4`** passed:

- `/tmp/loom-pg3-final-4/report.json`: foundation/store/engine/fresh-VM checks,
  **5 payload/collection tests**, **188 native tests** with **184 PostgreSQL
  instance starts**, and **39 SDK tests**. One dropped store COMMIT reply and
  three withheld engine COMMIT replies were observed; cleanup passed.
- `/tmp/loom-pg3-final-release-4/report.json`: **29 qualified release stages**,
  **581 suite tests**, two fresh consumer tests, packaging/releases, restore and
  browser qualification (**93.52 seconds**). This regression retains the
  Mnesia/ETS host profile; full SQL host qualification belongs to PG-6.

`/tmp/loom-pg3-final-results.json` joins these source-matched reports. The
[consolidated acceptance record](pg3-qualification.md) preserves earlier fixture,
marker-review and packaging-assertion findings, plus the isolated release copy's
dependency/generated-guard setup failures. Its continuation references already
passed stages on the same source; failed reports remain intact. No assertion or
timeout was weakened to pass those setup failures.

**PG-3 is closed. PG-4 is in progress:** [effect receipts](pg4-effects.md),
[outbox claims/recovery](pg4-outbox.md) and [receiver identity](pg4-receiver-identity.md)
are qualified as helper slices; example integration remains. Live preview data and
paused schedules were not migrated or seeded; no model provider was called.

## 2026-09-24 — PG-3 public payload compatibility

Two real codec mismatches were reproduced: accepted deeply nested workflow input
failed once wrapped in a private workflow record, and a valid dense 64-entry
activity window exceeded the private node budget. The tagged codec now allows
64 levels and 200,000 nodes while keeping its 4 MiB byte cap, parser guard,
canonical checks and existing-atom decoding. Public protocol limits are unchanged.
Older binaries cannot read newly written records that use the expanded limits;
see the [payload scope and remaining gap](pg3-payloads.md).

`/tmp/loom-pg3-payload-before-2.log` retains the pre-fix failures. The final
`/tmp/loom-pg3-payload-4/report.json` passed on source SHA-256
`2821e5e2d8d47bc2b054f10c8a543a55f49b32eb7e4a8c5e31904acd2a1909fa`:

- **Four payload tests** (8.19 seconds): last accepted and first rejected public
  byte/node/depth cases, persisted maximum submissions and replay after restart,
  real maximum operation results retained in tasks/attempts across restart,
  full activity-window storage, and atomic rollback of an oversized row plus
  a preceding valid write and counter allocation.
- Foundation/store/engine/fresh-VM checks, including the existing commit-loss
  fault cases; **176 native tests** with **170 PostgreSQL instance starts**
  (343.01 seconds), and **39 SDK tests** (11.99 seconds).

Initial database runs `payload-1` through `payload-3` retain fixture setup/matching
failures; the fixed fixture uses the actual store close function, pauses through
the Control API and matches the bounded query's result envelope. No production
or test timeout was increased.

On the same source, `/tmp/loom-pg3-payload-release/report.json` passed native/SDK
checks, then encountered three Code-suite timing failures (a streaming mailbox
wait, child startup and an ETS workflow wait). Repeating that suite with the
**same seed 587940** and unchanged limits passed all 65 tests in 11.65 seconds.
Remaining release stages then passed in
`/tmp/loom-pg3-payload-release-remaining/report.json`, including restore, packages
and browser validation (**94.63 seconds**). The failed report remains intact.

`/tmp/loom-pg3-payload-results.json` joins **29 qualified release stages**, **580
suite tests** (native 265, SDK 39, Code 65, dashboard 63, remote 11, host 135,
retention 2), and two fresh consumer tests. All report fingerprints match the
unchanged candidate. The release profile remains Mnesia/ETS. Both profiles pin
CPUs 1–4; PostgreSQL additionally uses `ERL_FLAGS='+S 4:4 +sbt db'`.
Python syntax, changed Markdown links and diff checks pass.

**PG-3 stays open.** Four individually valid failed results with distinct attempt
identities and 1,048,000 output bytes each exceed the codec byte bound when copied
into one task's `execution_history`; the diagnostic is retained at
`/tmp/loom-pg3-payload-history-gap.log`. Resolve accumulated history with bounded
storage while preserving all attempt evidence, finish the other retained-row and
transaction/error checks, then run the final combined phase qualification. This
slice establishes single-message and activity-window compatibility, not complete
retained-history parity or the later performance/migration gates.

## 2026-09-23 — PG-3 connection outages and uncertain command replies

Public Control API process exits/timeouts now return `unavailable` with
`durability: unknown`; reads retain ordinary `unavailable`. A new loopback fault
proxy holds responses only after confirmed COMMIT. Real engine cases kill the
command service, kill its caller, or wait for the actual API timeout. Recovery
retains the receipt; replay after a newer setting returns the old receipt without
reapplying the old setting. A connectivity outage stops the instance and local
worker, refuses startup, and requires explicit recovery with an advanced epoch
and suspended interrupted work. See the [scope and reproduction](pg3-outages.md).

`/tmp/loom-pg3-outage-2/report.json` passed on source fingerprint
`e5542ef11e365d023c83616c2580f4746c6a1feb0c6e07ef7526e67059cace4b`:
foundation/store checks, **three confirmed engine COMMIT replies held**, engine
faults (17.03 seconds), fresh-VM recovery (3.73 seconds), **176 native tests** and
**170 PostgreSQL instance starts** (335.38 seconds), plus **39 SDK tests** (11.06
seconds). One store COMMIT reply was deliberately dropped. The initial `outage-1`
engine stage exceeded its existing deadline because of artificial TCP buffering
in the new proxy; TCP_NODELAY fixed the fixture without increasing any limits.

The release regression found a sample-host artifact export instability. The
retained decoded JSON was identical after restore, but VM-dependent atom-map key
order changed bytes and SHA-256. The exporter now sorts rendered JSON keys
recursively. The existing five-VM backup/restore/reopen/corrupt/partial drill passes
its exact-byte assertions; diagnostics remain in
`/tmp/loom-outage-restore-diagnostic.log`, and passing evidence in
`/tmp/loom-outage-restore-fixed.log`.

The final source fingerprint is
`57f5a45b63993f50073c125d57b60b8996ec1ccac0019db296595520990d964d`.
Only `examples/dashboard_host/lib/dashboard_host/artifacts.ex` changed after the
PostgreSQL qualification; core/store/SDK and PostgreSQL test sources did not.
The affected host suite passed again, and outstanding release stages completed
in `/tmp/loom-pg3-outage-release-remaining/report.json`, including browser checks
in **94.43 seconds**. `/tmp/loom-pg3-outage-results.json` joins those results with
unchanged-component passes from `/tmp/loom-pg3-outage-release/report.json`: **29
qualified release stages**, **577 suite tests**, and two fresh consumer tests.
The initial failed report is preserved. This is explicitly component-scoped
combined evidence across the two fingerprints, not a single-candidate PG-3 exit
gate. Python syntax, changed Markdown links and diff checks pass.

The test runtime pins CPUs 1–4; PostgreSQL uses `ERL_FLAGS='+S 4:4 +sbt db'`.
The release profile remains Mnesia/ETS. The live preview was not changed. PG-3
still requires accepted payload maxima, the remaining transaction/error audit
and final combined phase qualification. Server crash, disk/restore and failover
operating qualification retain their later planned gates.

## 2026-09-23 — PG-3 cold workflow recovery and native vocabulary

A real fresh-VM regression reproduced `invalid_store_encoding` while reading
valid retained workflows. PostgreSQL instance startup now loads Loom's installed
core/store module catalogue before opening the store or acquiring ownership.
The codec still rejects unknown atoms; no database-controlled atom creation,
host callback discovery, payload rewrite or SQL migration was introduced.

The new `fresh-vm` stage kills a producer VM with SIGKILL and starts an independent
recovery VM without its producer module or workflow/assertion terms. It verifies
advanced ownership, preserved completed snapshots/events, suspended interrupted
workflows, retained attribution/corrected measurements and idempotent receipts,
with no operation replay. A corpus covering all atoms in the shipped native
modules decodes before query terms are sent; a producer-only host atom remains
absent and its record fails closed.

`/tmp/loom-pg3-fresh-7/report.json` passed on source fingerprint
`50662bdab97420a446c0790bda96ed0c69c1ab5d48a60dabb2d5ade1acc6810e`.
Fresh-VM recovery passed in 3.50 seconds, native parity passed **176 tests** with
**170 PostgreSQL instance starts** in 337.48 seconds, and all **39 SDK tests**
passed. Foundation/store/engine fault checks passed, including one deliberately
lost COMMIT reply. Explicit Mnesia/direct ETS fixtures keep their original backend.
The qualified Linux test command pins CPUs 1–4 and sets
`ERL_FLAGS='+S 4:4 +sbt db'`; production configuration and test limits are unchanged.

Earlier evidence is retained: `fresh-3` reproduced the pre-fix decoding failure;
`fresh-4` crossed overnight host suspension and was stopped; `fresh-5` and
`fresh-6` encountered native timing failures. An isolated comparison of the
unchanged activity test passed against both the committed and current startup
code (81.752 and 79.479 seconds overall), close to its 80-second burst wait.
See the [cold-recovery record](pg3-fresh-vm.md) for exact paths and limits.

The same source passed **28** release stages in
`/tmp/loom-pg3-fresh-release/report.json`, including **577 suite tests** (native
262, SDK 39, Code 65, dashboard 63, remote 11, host 135, retention 2), fresh package
consumers, restore/recovery and packaging. Its browser stage timed out waiting
for a new sample approval gate. Only that stage was repeated on a fresh disposable
host with the pinned test runtime; it passed in **100.27 seconds** in
`/tmp/loom-pg3-fresh-browser/report.json`. The initial failed report is unchanged.
`/tmp/loom-pg3-fresh-results.json` joins the source-matched PostgreSQL evidence,
28 passed release stages and passing browser retry into **29 qualified stages**.
This release regression still uses Mnesia/ETS, not a PostgreSQL dashboard cutover.
Python syntax, changed Markdown links and diff checks pass.

**PG-3 remains open:** remaining operational errors, unavailable-primary behavior,
process-level COMMIT uncertainty, accepted payload maxima and the final combined
phase qualification. Cold-start vocabulary and same-version workflow recovery
now have direct coverage; cross-version migration remains in its scheduled phase.
No live-data migration, model calls or repository commits were made.

## 2026-09-22 — PG-3 authorization outside PostgreSQL retries

Budget, outstanding-capacity and schedule commands retain writer admission across
snapshot, final host authorization and commit. Policy runs outside SQL; confirmed
rollback retries repeat only database work. Permissions revoked during store waits
still deny commands, including receipt replay. A runtime guard rejects indirect
policy calls from active PostgreSQL transactions. Temporary legacy backends keep
their prior transaction behavior; this is not the backend cutover.

`/tmp/loom-pg3-auth-1/report.json` passed on source fingerprint
`e990d1df34f16c02cd94670a7e1df784bc093736069ec16d7b1167fb74afc188`.
Coverage includes a real serialization conflict, injected snapshot serialization
and write deadlock, policy call counts, denial, exception cleanup, nesting/reentry
rejection and one deliberately lost COMMIT reply with a retained receipt and no
policy replay. Native parity passed **176 tests** with **170 PostgreSQL instance
starts**; all **39 SDK tests** passed. Explicit Mnesia/direct ETS fixtures retain
their original backend. The engine guard assertion and existing revocation-while-
waiting, stale-revision and receipt replay cases passed.

The unchanged candidate passed all **29** release stages in
`/tmp/loom-pg3-auth-release/report.json`: **577 suite tests** (native 262, SDK 39,
Code 65, dashboard 63, remote 11, host 135, retention 2), fresh package consumers,
restore/recovery, packaging/releases and browser validation (90.13 seconds).
`/tmp/loom-pg3-auth-results.json` joins both reports with the verified current source
fingerprint. Changed Markdown links and diff checks pass. The release regression
uses the existing Mnesia/ETS profile, not a PostgreSQL dashboard deployment.

**PG-3 remains open:** remaining callback/error interleavings, unavailable-primary
behavior, process-level COMMIT uncertainty, fresh-VM workflow recovery and
accepted payload maxima still need qualification. See the
[authorization audit](pg3-authorization.md) for scope, limits and reproduction.
No live-data migration, model calls or repository commits were made.

## 2026-09-22 — PG-3 indexed retries and paged reconciliation recovery

Schema 6 projects pending retry times into the existing workflow due index and
adds an indexed pending-reconciliation flag to attempts. Retry polling selects
the earliest 16 candidates in SQL; interrupted inspection/cancellation recovery
walks keyset pages of 128 and finishes each read before recording interruptions.
Writes maintain projections atomically, and existing authorization/command checks
remain in the activation paths. No inspect/cancel callback is replayed at startup.

`/tmp/loom-pg3-pending-1/report.json` passed on source fingerprint
`996a566e07f20ffb7b294e78a1f90fbb465556fdb37c11081c46c32a32321d86`.
Foundation/store/engine coverage includes a multi-page schema-5 upgrade, rollback
on a malformed late row, byte-preserved payloads with unknown host atoms, due-time
ties/boundaries, cancelled schedules, 260 pending attempts with changing prior-page
membership, atomic rollback, instance isolation, unrelated corrupt payloads and
index eligibility. The native suite passed **176 tests**, with **170 PostgreSQL
instance starts** recorded by the harness. Added PostgreSQL instance restarts
cover pending delayed retry, inspection and cancellation. All **39 SDK tests**
passed. Explicit Mnesia/direct ETS fixtures retain their original storage, and the
new restart cases are same-VM tests, not fresh-VM qualification. One deliberately
lost COMMIT reply was observed.

The unchanged source passed all **29** release stages in
`/tmp/loom-pg3-pending-release/report.json`: **577 suite tests** (native 262, SDK 39,
Code 65, dashboard 63, remote 11, host 135, retention 2), two fresh consumers,
restore/recovery, packaging/releases and browser validation (93.81 seconds).
`/tmp/loom-pg3-pending-results.json` joins the reports. Python syntax, changed
Markdown links and diff checks pass. Release regression uses the existing
Mnesia/ETS profile, not a PostgreSQL dashboard cutover.

**PG-3 remains open:** the identified whole-instance core payload scans are now
replaced, but transaction callback/error paths, unavailable-primary behavior,
process-level COMMIT uncertainty, fresh-VM recovery and accepted payload maxima
still need their remaining qualification. See [pending-work details](pg3-pending-work.md)
and the [query audit](pg3-query-audit.md). Fixed PG-6 performance gates remain
unchanged. No live-data migration, model calls or repository commits were made.

## 2026-09-22 — PG-3 accounting projections and correction receipt indexes

Schema 5 stores exact attempt charges and held-reservation flags with each attempt
write. Admission reads scalar SQL totals and preserves unknown-history denial;
correction receipt reuse uses an indexed lookup under the same transaction as the
correction. Cost-ledger startup reconstruction now uses coherent keyset pages.
The explicit migration backfills old attempts in pages without rewriting payloads
or interning host atoms, and rolls back the whole upgrade on a malformed row.

`/tmp/loom-pg3-accounting-2/report.json` passed on source fingerprint
`c5fbf2f78a29e692180a8da72275f933fcdbdf0fe62166b568a708f83c1e6bfd`.
Foundation/store/engine checks include upgrade rollback, multi-page backfill,
unknown costs, binary receipts, isolated instances, totals beyond bigint,
overwrite/delete/rollback projection maintenance and index eligibility. The native
suite passed **175 tests** with **167 PostgreSQL instance starts**, including a
cross-workflow correction receipt race. All **39 SDK tests** passed; explicit
Mnesia/direct ETS fixtures retain their original storage. One deliberately lost
COMMIT reply was observed. Earlier failed fixture-cleanup evidence is retained in
`/tmp/loom-pg3-accounting-1`.

The identical source passed all **29** existing release stages in
`/tmp/loom-pg3-accounting-release/report.json`: **575 suite tests** (native 260,
SDK 39, Code 65, dashboard 63, remote 11, host 135, retention 2), two fresh consumer
tests, recovery/restore, packages/releases and browser validation (89.30 seconds).
`/tmp/loom-pg3-accounting-results.json` joins the reports. Python syntax, changed
Markdown links and diff checks pass. This release regression uses the existing
Mnesia/ETS profile, not a PostgreSQL dashboard cutover.

**PG-3 remains open:** due retries and interrupted reconciliation discovery, plus
the remaining transaction/failure/fresh-VM and payload-limit audit. See the
[accounting record](pg3-accounting.md) for implementation, limits and reproduction.
Exact SQL aggregates still visit relevant index entries; fixed PG-6 performance
gates are unchanged. No live data migration, model calls or repository commits
were made in this slice.

## 2026-09-22 — PG-3 scoped queries and native PostgreSQL parity

Workflow inspection, continuation, repair history, recovery and notification reads
now select only the relevant workflow's tasks/attempts on PostgreSQL, with explicit
overflow instead of an unbounded fallback. Startup walks active/cancelling
workflows in keyset pages of 128. Schedule reads enforce the existing cap in SQL.
Additive schema 4 supplies the partial recovery index and retains prior migration
checksums. Migration execution accepts the pinned driver's single-statement result
shape as well as multi-statement results.

`/tmp/loom-pg3-reads-4/report.json` passed on source fingerprint
`8980292b6525a40ef557ea0ec92477f4aa8d0f70205b89735fde067e6c6d22c7`.
Foundation/store/engine qualification includes scoped corrupt-neighbor isolation,
a 10,001-attempt overflow boundary, recovery page/status transitions and index
eligibility. Seven existing native modules passed **174 tests**, with **166 actual
PostgreSQL instance starts** recorded by the harness. All **39 SDK tests** passed.
Explicit Mnesia and direct ETS fixtures retain their original storage; the mixed
suite is not proof of PostgreSQL fresh-VM recovery. One deliberately lost COMMIT
reply was observed. Fixture foreign-key parents, stable requester identities,
startup readiness and PG-only burst waits were corrected without relaxing SQL
constraints, codec rules, burst assertions or production deadlines.

The unchanged source passed all **29 release stages** in
`/tmp/loom-pg3-scoped-release/report.json`: **571 suite tests** (native 256, SDK 39,
Code 65, dashboard 63, remote 11, host 135, retention 2), two fresh consumers,
recovery/restore, packaging/releases and browser validation (87.17 seconds).
`/tmp/loom-pg3-scoped-results.json` joins the successful reports. Python syntax,
changed document links and diff checks pass.

**PG-3 remains open:** exact accounting/receipt and due-work queries plus the
remaining transaction/failure/fresh-VM audit are recorded in the
[query audit](pg3-query-audit.md), along with failed development evidence and
reproduction commands. The live dashboard/data are unchanged; no paid provider
calls or repository commits were made in this slice.

## 2026-09-22 — PG-3 initial engine/SDK integration

Implemented explicit PostgreSQL instance configuration and the `Loom.Postgres`
setup facade. Ownership loss now stops the entire instance and local workers;
the temporary host child requires explicit restart. Interrupted workflows suspend
without blind replay. Dispatch rechecks ownership after authorization. Native
Control/Query boundaries normalize operational failures and preserve directly
observed COMMIT uncertainty without replaying callbacks.

Real workflow execution exposed an invalid event sequence uniqueness assumption:
additive schema 3 preserves the original migration checksums and native payloads
while indexing retained events by workflow/event ID. Concurrent SDK workflows also
exposed ordinary writer snapshot contention; admission now serializes writers
before their SERIALIZABLE snapshot, retaining bounded retries and epoch fencing.

`/tmp/loom-pg3-final/report.json` passed on source fingerprint
`618572f67357c0942e520408eb7a53541678cbb5f5d1b120871e4d04165b6d95`.
It includes foundation/store failure injection, twelve contending writers with one
callback each, normal workflow/gate/restart, owner connection/process death,
ownership loss during authorization, and service-restart guard coverage. All 39
SDK tests pass with PostgreSQL in the shared workflow fixture; explicit ETS/Mnesia
fixtures retain their original backends. Exactly one lost COMMIT reply was observed.

The identical source passed all **29** existing release stages in
`/tmp/loom-pg3-release/report.json`: **571 suite tests** (native 256, SDK 39, Code 65,
dashboard 63, remote 11, host 135, retention 2), two fresh consumer tests,
recovery/restore, packages/releases and browser validation (99.99 seconds).
`/tmp/loom-pg3-results.json` joins the two successful reports. The release regression
uses its existing Mnesia/ETS profile; it does not qualify a PostgreSQL dashboard
cutover. Python syntax, SDK formatting, changed document links and diff checks pass.

**PG-3 remains in progress.** Full native workflow/control parity, operational scan
bounds and the remaining transaction/failure/fresh-VM recovery audit must pass
before moving to PG-4. See [the integration record](pg3-integration.md) for exact
coverage, retained failed-run evidence and the reproduction command. Existing live
data and preview schedules remain untouched; no paid provider calls or repository
commits were made in this implementation slice.

## 2026-09-22 — PG-2 transactional PostgreSQL store and ownership

Implemented the scoped native SQL store, typed record projections and bounded
creation/finish/attempt queries. Added pinned process-local transactions, coherent
read-only snapshots, conditional commits, transactional counter floors, bounded
serialization/deadlock retry, and an explicit `commit_unknown` error that never
replays a callback. Pool cleanup now preserves an already acknowledged commit.
The additive schema-2 migration leaves schema 1 unchanged and qualifies forward
upgrade while refusing downgrade.

A separate session owns each instance through a collision-free persisted lock
identity and epoch. Mutating transactions lock the instance row and validate epoch,
backend/session lock and ready state before work and commit. Ownership loss is
fail-stop and notifies the parent; explicit replacement advances the epoch. Tests
cover suspended stale owners, in-flight writes, independent BEAM VMs and SIGKILL.

`/tmp/loom-pg2-final/report.json` passed on source fingerprint
`88a8aaf22526e3a2b11ac4e738232540f9cfdc78c23af7f6faee2e7c5877a223`.
The runner includes the foundation suite and shared ETS/Mnesia/PostgreSQL conformance,
actual serialization/deadlock races, snapshot isolation, counter commit ordering,
killed-borrower cleanup and indexed query-plan eligibility. Its local protocol proxy
observed and dropped exactly one committed reply; the caller received uncertainty,
ran once, and subsequently found its durable receipt. The unchanged candidate
also passed all 29 existing release stages: 570 suite tests, two fresh consumers,
recovery/restore, packages/releases and browser validation. Results are recorded
in [PG-2 qualification](pg2-qualification.md).

**PG-3 is next:** engine/SDK storage configuration, owner-loss handling, durable error
propagation and full workflow/query parity. The native store is not yet a selectable
engine storage option. The live preview remains on its existing data, with schedules
unchanged. No paid provider calls or repository commits were made in this slice.

## 2026-09-22 — PG-1 PostgreSQL foundation

Implemented the first phase of the accepted single-durable-backend transition:
PostgreSQL 18.6 pinned by image digest, native `epgsql` 4.8.0 / `pooler` 1.7.0,
strict TLS/role/timeouts configuration, explicit locked/checksummed SQL migrations,
read-only schema checks, 20 relational application tables with scoped keys/indexes,
a bounded versioned native-term codec and a disposable database qualification runner.
The store behavior now includes the instance-scoped data/query callbacks. Pool
startup checks schema compatibility; checkout/return reset transaction/session state,
and borrower death discards the connection. Mix/rebar dependencies and consumer
lockfiles are pinned; fresh releases check that migration assets are packaged.

The real PostgreSQL runner passed at `/tmp/loom-pg1-final-qualified/report.json`:
three pure tests plus a database scenario covering concurrent/replayed/rolled-back
migrations, schema drift/version checks, runtime permissions, verified/rejected TLS,
query timeout/cancellation, connection replacement and pool cleanup/backpressure.
Expected failure-injection diagnostics are retained. A driver startup isolation fix
prevents rejected TLS handshakes from killing the caller. The release runner now
separates dependency compilation from the strict Xref gate and copies its lockfile
and migration assets into the isolated build. The pinned driver emits an upstream
OTP 29 deprecated-catch compiler warning; no vendor patch or warning suppression
was introduced.

Existing regression coverage passed: 568 suite tests, two fresh-consumer tests,
all 28 non-browser release stages and browser validation. The browser-only retry
used an installed Chromium binary after the default executable was missing; all
evidence shares the same source fingerprint. Results are recorded in the
[PG-1 qualification](pg1-qualification.md), with the fixture guide and numeric future
load/recovery gates. PostgreSQL transaction/instance ownership implementation is
**PG-2, next**. This is not workflow-backend parity, data migration, durable-media
qualification or SaaS implementation. The live preview and paused schedules remain
unchanged; no model provider was called. Changes remain uncommitted.

## 2026-09-22 — PostgreSQL transition decision and detailed plan

Recorded [ADR 0011](../internal/decisions/0011-postgresql-single-durable-store.md) after the user
selected a single durable backend. The [transition plan](design/postgresql-transition.md)
fixes eight phases from PostgreSQL foundations through Mnesia removal. It inventories
the main store plus directly coupled effects, outbox, SDK helpers, imports, host
business tables, receiver identity, release tooling and multi-VM qualification.

The plan defines transaction/snapshot/counter semantics, lost commit acknowledgement,
cross-process ownership/fencing, lossless codec requirements, offline schema-9 export,
staged resumable import, host-data coordination and the pre/post-cutover rollback
boundary. It fixes the final single-backend gate and the first implementation step,
PG-1. SaaS, Airlock and new dashboard work are excluded; D6 remains complete.

Inspected the current repository and official PostgreSQL/epgsql documentation.
Documentation-only change: local links and `git diff --check` verified. Runtime tests
were not repeated; no database, dependency, live preview or runtime code was changed.
The proposed commands are explicitly marked unimplemented. Implementation, migration
and PostgreSQL qualification remain pending; this entry is not evidence they passed.


## 2026-09-22 — Durable host reports and artifact lifecycle closure

Committed and pushed the previous working tree to main as `4d0f5b4`, then completed
the user's explicitly authorized three-item follow-up together:

- Generic native/SDK `report_attempt` commands retain model/source identities beyond
  rolling activity and accept late/corrected absolute measurements. Dedicated current
  authority, exact attempt ownership, expected revisions, normalized idempotency,
  reasons and a bounded 32-revision audit prevent silent overwrites/double-counting.
  Existing worker reports remain retained; effective workflow totals use the override.
- Dashboard shows retained attribution and expandable report history, clears revoked
  evidence, and preserves the disclosure through refresh. The manually started host
  sample demonstrates post-completion identities and correction from 123 to 125 input
  tokens. It makes no model calls and creates no automatic recurring sample.
- JSON/patch formats and native-versus-host archival responsibilities are explicit.
  Host expiry removes links/metadata and rejects saved downloads. Native restored
  evidence reproduces the qualified generated JSON; missing Git objects remain
  unavailable until the host restores their bytes. No archive service is added.

Store schema 9 fences older binaries that ignore effective corrections. Nonempty
supported namespaces retain a pre-upgrade backup; older writers must be quiescent.
Tests preserve legacy rows, settings and indices, as well as current reports, audit
history and duplicate receipts across full backup/restore and abrupt reopen.

All 28 stages passed in `/tmp/loom-d6-reports-lifecycle/report.json`: 565 suite tests
(native 250, SDK 39, Code 65, dashboard 63, remote 11, host 135, retention 2), two
independent package-consumer tests, architecture, formats, fresh xref, crash/recovery,
full restore, packaging, production release and Chromium 151.0.7922.34 (100.03 seconds).
The entire run used one source fingerprint:
`406b1f24b528d4b174f337ca58214afdeaa2c8cac7fb8aca11dad103f4f29c7d`.
The mobile report screenshot was visually inspected. All agent fixtures were local;
no paid API or live LLM calls were made. The implementation and qualification record are delivered together.

How to check: open the preview, click **Start a sample run** once, wait for the
approval gate, select **draft**, then open **Retained attribution → Report history**.
The current retained usage is 125 input tokens; historical activity keeps 123.
See [contract and limits](design/attempt-reports.md), [artifact lifecycle](design/artifact-availability.md)
and the updated [D6 closure record](d6-qualification.md). Airlock and SaaS remain
separate future work; no additional D6 slice is implied.


## 2026-09-22 — D6 closure against the original acceptance gate

Audited the original D6 roadmap at `4ae079f` after the user objected to continuously
expanding scope. Its coding/non-coding shared-contract acceptance gate is already
implemented and qualified. Late/corrected measurements, longer-lived attribution,
additional provider coverage and extra archive facilities had been incorrectly
promoted into completion blockers. They remain unimplemented optional extensions,
not hidden requirements of the closed milestone.

[D6 qualification](d6-qualification.md) now fixes the completed scope, acceptance
map, existing measurement/retention limits and exact test evidence. The roadmap,
architecture and implementation checkpoint agree: D6 implementation and
qualification are complete for that profile; the current working-tree changes
await commit/push. Airlock and shared-service work remain future tracks.

This closure is documentation-only. The audit checked the 27 passing non-browser
stages (559 suite tests plus independent consumers), the passing complete browser
rerun and its documented wait-assertion correction. Current non-Markdown sources
match final SHA-256
`645b8294c77ea94b1b68f321ab9ce30b9229c2755b375122ef2419a14a4f1af0`.
No new feature, provider call or preview run was introduced. Earlier entries below
retain their historical scope statements; this closure supersedes those blockers.

## 2026-09-22 — Planned Airlock execution integration

Recorded the user's future integration direction in
[ADR 0010](../internal/decisions/0010-airlock-agent-execution.md): Airlock will deploy agents in
sandboxes and collect execution information; a host adapter maps it into Loom's
generic contracts. Loom retains workflow state, authority and dashboard ownership.

Read-only inspection of the clean local Airlock checkout at
`eecee08411ecdade9065014a11bd83c4aeee2a64` checked its README/architecture, Runner,
AttemptAuthorizer and ModelGateway.Host contracts. These expose relevant integration
points but do not establish durable report delivery or qualified Loom recovery.
The decision records those as future adapter responsibilities. No Airlock files,
dependencies or runtime behavior were changed, and no sandbox or model call was
started. This is a documentation change; implementation and conformance tests are
future work and do not block D6's generic evidence gate.

## 2026-09-22 — D6 scope correction: deployer-owned agent integrations

The user clarified that Loom must provide a generic dashboard; deployers communicate
with individual agents and submit normalized evidence. The canonical architecture,
dashboard roadmap and next implementation checkpoint now make this boundary
explicit. Additional provider parsers, product export formats and archive services
are not dashboard completion requirements. Earlier entries below record the work
and scope assumptions at the time; the revised D6 gate supersedes their provider
coverage follow-ups.

Existing activity, measurements, attribution, evaluations and artifact contracts
already separate the generic dashboard from Loom Code's producer adapters. Those
optional adapters remain product integrations. Remaining D6 work is generic
late/corrected measurement ingestion, retained host-supplied attribution, artifact
lifecycle boundaries and final contract qualification, including an unknown agent
label without dashboard code changes. No new provider integration work is planned
as part of that gate.

This correction changes documentation and scope only; existing runtime changes and
their qualification evidence remain unchanged. To check the boundary, follow the
public activity and inspection contracts from a host producer into the dashboard;
neither a provider registration nor a provider-specific UI module is required.

## 2026-09-22 — D6 OpenCode step token reports

Implemented [OpenCode step reporting](design/opencode-token-reporting.md) on base
`a16e894`, using the pinned v1.2.27 CLI, schema and normalization sources. The
allowlisted step-finish parser adds cache reads/writes to normalized input and
preserves output/reasoning dimensions separately. Invalid/missing/overflowing
dimensions stay unknown independently. Cost, aggregate total, session/part IDs and
private provider content are excluded. The shared dashboard accepts scope `step`
and explains its incomplete coverage. No native schema or financial accounting
behavior changed; retained OpenCode attempt usage remains Unknown.

All **559 suite tests** passed: native **247**, SDK **39**, Code **64**, dashboard
**63**, remote host **11**, dashboard host **133**, separate retention **2**. The
independent embedded/dashboard package consumers passed their tests, and recovery,
full restore, abrupt reopen, cancellation/retry/repair/schedules, architecture and
production packaging passed. Architecture remains **62 engine / 15 product modules**,
public SDK only. The expanded Code/dashboard consumer runs Codex, Claude and
OpenCode fixture executables through real workflows. OpenCode activity shows
123 input (16 cache-read, 7 cache-write), 11 output and 2 reasoning tokens while its
retained attempt report and workflow total remain Unknown. All three candidate
patches still reproduce their recorded trees.

The first integrated browser run failed an existing schedule-form visibility
assertion immediately after `selectOption("coalesce")`. The test was reading the
DOM before the server-handled LiveView change completed. It now waits for the
hidden state with the normal bounded Playwright timeout. No application code
changed after the suite passed. The complete browser flow then passed in **92.91 s**.
This preserves the original failed evidence rather than rewriting its result:

- `/tmp/loom-d6-opencode-usage/report.json`: 27 non-browser stages passed; original
  browser race failed. Source SHA-256:
  `801720b89de87238305c1f4cb50a8da0f4549d5bb26473eaf10e34f38d555c5c`.
- `/tmp/loom-d6-opencode-browser/report.json`: final diff and complete browser rerun
  passed; records the prior report and correction. Final source SHA-256:
  `645b8294c77ea94b1b68f321ab9ce30b9229c2755b375122ef2419a14a4f1af0`.

Reconstructing the original digest with only that assertion reverted in memory
confirmed it was the sole source change between reports. Separate Chromium checks
verified the saved OpenCode activity HTML's exact token cells, loaded dashboard
styles, mobile fit and keyboard horizontal scrolling. Desktop/mobile screenshots
were visually reviewed; evidence is in
`/tmp/loom-d6-opencode-usage/opencode-visual.json` and neighboring PNGs.

The live preview at `http://localhost:4115/loom` was refreshed with the existing
database. Read-only verification preserved the existing 316-byte report checksum,
disclosure/reconnect/mobile behavior and both paused recurring schedules. No runs
were added and no live models or paid APIs were called.

To inspect the new evidence without populating the preview, open
`/tmp/loom-d6-opencode-usage/code-inspection-artifacts/opencode/model-activity.html`.
To repeat, run `python3 scripts/check_code_inspection.py --artifacts-dir
/tmp/loom-opencode-check` with a fresh directory. The static report, all three
candidate patches and checksum manifests are saved there. Actual coding hosts show
the same rows under **Model and tool activity → Reported token usage**. The current
non-coding preview retains its synthetic sample; old runs are not backfilled.

D6 remains open for remaining provider/whole-attempt coverage, broader retained
attribution, late/corrected measurements, remaining artifact/archival scope and
final supported-scope qualification. Source inspection and local fixtures do not
establish live OpenCode/provider qualification.

## 2026-09-22 — D6 complete candidate patch export

Implemented [candidate patch export](design/candidate-patch-export.md) on local base
`734c142`. Loom Code supplies a product-owned helper for completed version-2
candidate/publish attempts. Native access is checked before and after extraction;
hosts still authorize source disclosure and own HTTP delivery. Immutable recorded
Git trees produce a complete binary-capable patch, bounded to two seconds and
256 KiB, with exact byte size and SHA-256. Oversized/native-omitted evidence returns
no partial file. Missing objects, unsupported text encodings and revoked access
fail closed. No generic engine fields, operation versions or dashboard dependencies
were added to the product.

All **six targeted qualification stages passed**: architecture, diff hygiene,
**60 Code tests**, formatting, the independent coding/non-coding dashboard consumer
and the production Code release. The consumer exercised both deterministic Codex
and Claude CLI fixtures, rendered patch catalog metadata through the existing shared
component, applied each patch to a fresh base checkout and matched the candidate
tree ID. Native and product revocation deny subsequent exports and clear metadata.
Unit tests additionally cover binary changes, deletion, file modes, symlinks, empty
patches, overflow, native output omission, malformed/missing objects, wrong scopes,
Git replacement objects, disabled diff helpers and revocation between reads.

Architecture remains **62 engine / 15 product modules**, consuming only the public
SDK. Qualification report: `/tmp/loom-d6-candidate-patch/report.json`, source SHA-256
`be6e503e360976fffa05a2bd5f1357fd5ffe4a10df2de734c0b2db46ecc4724f`.
The full unrelated native/host/browser suite was not rerun for this product API
change; shared dashboard assets and HTTP routes are unchanged. No paid providers,
publication or preview database changes were involved.

To inspect the qualified output, open
`/tmp/loom-d6-candidate-patch/patches/codex/candidate.patch` and its neighboring
`candidate-patch.json`; compare `sha256sum` and `wc -c` with the manifest. To repeat,
run `python3 scripts/check_code_inspection.py --artifacts-dir /tmp/loom-patch-check`
with a fresh destination. The current non-coding preview retains its JSON report
download. A coding host must wire its authorized callback/route to expose the patch
under **Artifacts → Candidate patch / File details**.

Native backups alone do not preserve Git repositories. Archival/pinning/expiry and
additional export formats remain explicit product/host scope; this does not close
D6. Remaining provider coverage, broader retained attribution, late/corrected
measurements and final supported-scope qualification also remain open.

## 2026-09-22 — D6 artifact availability and download metadata

Implemented [artifact availability](design/artifact-availability.md) on base `9bf5c49`.
The optional host catalog remains compatible with existing label/path entries and
adds available/omitted/expired/unavailable states. Non-downloadable states cannot
carry a path or file metadata. Available entries may supply bounded byte counts
and SHA-256; malformed values fail closed and missing values remain Unknown.
Metadata is in a compact File details disclosure that preserves open state through
live updates, with identity tied to the attempt and catalog entry.

The non-coding host uses one serialization routine for its catalog metadata and
authorized download bytes, adds a custom X-Content-SHA256 response header, and keeps
private/no-store attachment delivery. Omitted public output is explicit and cannot
be retrieved through this generated-report endpoint. Current native and artifact
permission is required before exposing even a status or checksum; revoked saved
links return generic 404 responses and stale metadata is cleared.

Focused contract and host tests passed, including legacy links, zero/missing sizes,
malformed metadata, unavailable states, URL restrictions, exact byte/hash matching,
real oversized native output, scope/attempt forgery and permission revocation.
No native schema, operation version or storage service was added. Full export,
archival and expiry enforcement remain host/product responsibilities; the example
host does not invent or run an expiry policy.

All **28 qualification stages and 545 suite tests** passed, plus two independent
consumer tests: native **247**, SDK **39**, Code **51**, dashboard **62**, remote host
**11**, dashboard host **133**, separate retention **2**. Full backup/restore and
abrupt reopen reproduce the selected completed report's bytes, size and checksum.
Packaging and production Code release passed. Chromium **151.0.7922.34** passed in
**79.12 s**, checking exact downloaded byte count/SHA-256, keyboard download, open
File details through live refresh and mobile fit. Architecture remains public-SDK-only,
**62 engine / 14 product modules**. Full report:
`/tmp/loom-d6-artifact-availability-final/report.json`, source SHA-256
`ca742bdc12ac148abb51c1a11bdff24ece92f29c3dfa8b9880adf682880c4b3f`.

Visual inspection identified cramped spacing below the focused File details summary.
Only a CSS margin and its compiled stylesheet changed afterward. Assets rebuilt,
and the full browser flow passed again in **77.78 s** on the final source; the mobile
screenshot confirms the extra separation and wrapped checksum. Follow-up report:
`/tmp/loom-d6-artifact-spacing/report.json`, final source SHA-256
`c2866c9bf51a5f915ee61fff8a1b5c84d81b4df3a199435cdc7c008beda4ad2d`.
No application logic changed after the full suite.

The preview at `http://localhost:4115/loom` was refreshed with its existing database.
A read-only check downloaded an existing 316-byte report, verified its checksum
against both the displayed metadata and response header, and checked disclosure
refresh, reload/reconnect and mobile fit. Both recurring schedules remain paused;
no preview runs were added and no paid LLM calls were made. To inspect it, open an
existing completed attempt and select **Artifacts → File details**, then download
**Execution report · JSON** and compare with `wc -c` / `sha256sum`.

D6 remains open for remaining provider coverage, broader retained attribution,
late/corrected measurements, product-specific full artifact export/archival and
final supported-scope qualification.


## 2026-09-22 — D6 candidate dependency and declared image evidence

Implemented [candidate lockfiles and declared execution images](design/evaluation-dependencies.md)
on base `8162246`. Loom Code repository configuration can opt into at most three
allowlisted root lockfiles and a digest-only host image declaration. Existing hosts
retain empty defaults. Workflow input cannot choose files, paths or images.

Validation augments its existing runtime observations after recording the candidate
tree, using a bounded Git tree query with replacement objects disabled. Only regular
blob identities enter evidence; symlinks, directories, missing files and observation
failures stay unknown. No lockfile contents, dependency resolution or registry calls
are involved. SHA-1 and SHA-256 object identities are supported. Image evidence is
explicitly Declared, never an assertion about an observed running container.

The same bounded environment inventory, stored provenance, candidate handoff,
comparison and retention contracts apply. Changed recorded dependency/image evidence
suppresses improvement/regression labels while retaining original outcomes. Partial
inventories do not establish installed dependencies or complete reproducibility.
No native schema, operation version, workflow API or dashboard renderer changed.

Focused Code and dashboard-host tests passed, covering both Git formats, changed
worktrees, replacement objects, symlinks, missing/unavailable evidence, configuration
bounds and inventory size limits. The non-coding sample has a clearly labeled
synthetic declared image. No live model or paid API was used.

The frozen candidate passed **all 28 stages and 543 suite tests**, plus two
independent consumer tests: native **247**, SDK **39**, Code **51**, dashboard **61**,
remote host **11**, dashboard host **132**, separate retention **2**. Both independent
CLI consumers verify stored lockfile identities against the recorded candidate tree,
image source/digest, carried evaluation identity and shared rendering. Recovery,
restore, retries, repair, schedules, packaging and production Code release passed.
Chromium **151.0.7922.34** passed in **79.48 s**, including the declared sample image
in evaluation details and comparison identities, keyboard/reconnect behavior and
mobile layout. Architecture remains **62 engine / 14 product modules**, public SDK
only. Report: `/tmp/loom-d6-dependencies-final/report.json`, source SHA-256
`a74e6c3085ae33048cbbc30f0b63b410b2adafe6c080716d03faa856239610f6`.

The existing preview at `http://localhost:4115/loom` was refreshed with its same
Mnesia database and inspected read-only. Historical comparison keeps unknown
provenance, bookmarks survive reload/reconnect, and the page fits mobile. Both
recurring schedules remain paused; no preview runs were added. To test the visible
image evidence, manually start a sample, select **draft → Product evidence → Draft
evaluation → Evaluation details**, and inspect **Synthetic image · no container**,
marked **Declared**. Code lockfile evidence requires the opt-in repository settings
in the linked design note.

The supported environment profile now includes selected root lockfile identities
and declared image digests. Complete installed-dependency attestation and automatic
running-container identification are not claimed. D6 remains open for remaining
provider coverage, attribution beyond retained Claude reports, late/corrected
measurements, artifact retrieval/lifecycle and final supported-scope qualification.


## 2026-09-22 — D6 provider-reported model attribution

Implemented [model attribution](design/model-attribution.md) on base `0922390`.
The activity view now distinguishes configured model labels from optional reported
invocation identities. The bounded, versioned metadata object accepts up to eight
unique names and 2048 JSON bytes. Malformed, oversized, missing or unsupported
attribution stays Unknown while valid numeric usage remains visible. Reported
names are escaped and pass through existing host redaction and read authorization.
No native schema, durable measurement or budget contract changes.

Claude CLI captures model identities from supported top-level result model maps,
including bounded error results. The corresponding result record keeps its identities
even if the executable later exits unsuccessfully. It does not inherit those names
into other events, infer names from configuration, or divide aggregate token counts
among models. Other providers and older activity remain unknown. This evidence has
the existing activity retention limits; durable per-model accounting remains open.

Focused parser and renderer checks passed. The non-coding host supplies explicitly
synthetic model identities for manually started samples; no real provider calls
are involved.

The frozen candidate passed **all 28 stages and 540 suite tests**, plus two
independent consumer tests: native **247**, SDK **39**, Code **48**, dashboard **61**,
remote host **11**, dashboard host **132**, separate retention **2**. Both independent
CLI consumers passed; the Claude consumer verifies multiple reported identities
beside its configured alias and unchanged absolute measurements. Recovery, restore,
retry, repair, scheduling, packaging and production release checks passed.
Chromium **151.0.7922.34** passed in **90.86 s**, including synthetic model identities,
per-record token attribution, pause/reconnect, read revocation and mobile layout.
Architecture remains public-SDK-only: **62 engine / 14 product modules**.
Report: `/tmp/loom-d6-attribution-final/report.json`, source SHA-256
`4cae91ab16f956527c05c01e8ac279a2f90963de57c1249305a21b47eff46a5c`.

The preview at `http://localhost:4115/loom` was refreshed using its existing Mnesia
database, then inspected read-only. Legacy evidence stays unknown, reload/reconnect
preserves the bookmark, and the page fits mobile. Both recurring schedules remain
paused and no preview runs were created. To test populated attribution, manually
start a sample and select **draft → Model and tool activity → Reported models**.
The two synthetic identities also appear on the token report, once.

D6 remains in progress: broader dependency/image capture, attribution beyond retained
Claude reports, remaining provider coverage, late/corrected measurements and artifact
retrieval/lifecycle remain open.


## 2026-09-22 — D6 recorded evaluation environment

Implemented [evaluation environment](design/evaluation-environment.md) on base
`6673017`. Shared provenance accepts an optional inventory of up to eight entries
and 2048 JSON bytes, with runtime/tool/dependency/image kind, name, version and
observed/declared source. Names and versions are bounded, duplicate identities and
unknown fields fail closed, and the original report bounds remain in place.
Evaluation details and comparison identities render escaped values in a compact
mobile layout. Inventories are explicitly partial; missing/nil/empty inventory
stays Unknown, and historical values are never replaced by current host versions.

Code captures Erlang/OTP, Elixir, loaded Loom Code version and an optional bounded
Git version observation before validation. A failed observation leaves Git unknown;
it does not independently fail checks. The non-coding host records its runtime and
SDK version during evaluation. Candidate handoff preserves the original inventory.
These are point-in-time host observations, not binary attestations or a complete
check-tool/dependency manifest. No native schema or operation version changed.

Comparison ignores inventory ordering and identifies matching, differing or unknown
recorded environments. Known differences prevent improvement/regression claims,
while original outcomes remain visible. Unknown inventory preserves the previous
evaluator-based outcome comparison with an explicit unknown-environment notice.
Conflicting copies of one source evaluation remain non-comparable. Earlier strict
dashboards may reject extended reports; producers/projectors and dashboard should
be upgraded together.

Focused schema, comparison, Code and LiveView checks passed, including historical
projection, unavailable tool observation, repair/candidate handoff, permission cleanup
and passive inspection. Both independent CLI fixture workflows preserve recorded
runtime/Git/package versions through the shared renderer. Restore checks verify the
exact stored inventory after full backup/restore and abrupt reopen. No live LLM
provider or paid API was used.

The final frozen candidate passed **all 28 stages and 536 suite tests**, plus two
independent consumer tests: native **247**, SDK **39**, Code **46**, dashboard **59**,
remote host **11**, dashboard host **132**, separate retention **2**. Recovery,
restore, retry, repair, scheduling, packaging and production Code release checks
passed. Chromium **151.0.7922.34** passed in **91.82 s**, including populated
environment disclosures, comparison identities, reload/reconnect and mobile layout.
Architecture remains public-SDK-only: **62 engine / 14 product modules**. Report:
`/tmp/loom-d6-environment-final/report.json`, source SHA-256
`0fed38a9dee0a1bfc9f10bad44fdcd21393680f916267b56c44eba824f5c1332`.

The existing preview at `http://localhost:4115/loom` was refreshed with its same
Mnesia database and inspected read-only on desktop/mobile, including reload and
reconnect. Older Release notes evidence keeps unknown environment information;
both recurring schedules remain paused and no preview runs were added. To test
populated inventories, manually start a sample and open **draft → Product evidence
→ Draft evaluation → Evaluation details**. Compare review against draft and expand
Evaluation identities to inspect the carried inventory.

The shared-service product evolution remains documented separately in
[ADR 0009](../internal/decisions/0009-shared-loom-service.md). Kestra is recorded on the roadmap
as a competitor to study later for the service/SaaS variant; that research does not
replace current D6 work. Broader dependency/image capture, actual model attribution,
remaining providers, late/corrected measurements and artifact lifecycle remain open.

## 2026-09-21 — D6 recorded evaluation comparison

Implemented [evaluation comparison](design/evaluation-comparison.md) on base
`a79567c`. The dashboard compares exact attempts within one run, including different
repair steps. Baseline selection pins both attempts in the URL; reload and live
updates preserve the choice. Check panels match by ID and rows by unique exact label.
Matching recorded evaluator/version and candidate type allow failed → passed and
passed → failed comparisons. Changed/unknown evaluator identity, missing checks,
ambiguous labels and unknown outcomes remain explicit. Carried evidence is identified
as the same recorded evaluation; contradictory copies receive no trend claim.
Both original outcomes/details are escaped. Collapsed identity disclosures keep the
comparison readable on mobile. No native schema or product policy changes were made.

Baseline extraction checks current native and host product access, binds the report
to the exact target, and rechecks selected native access after the callback. Missing,
cross-workflow or denied baselines clear prior comparison content. Selecting a new
step or workspace clears the baseline. Reads never execute checks or modify runs.
The picker uses the snapshot's recent attempt window; older retained targets remain
available through exact bookmarks. Cross-run comparison and a complete attempt
history picker are outside this slice.

Focused tests cover outcome direction, evaluator changes, candidate type/fingerprint,
legacy unknowns, duplicate/missing checks, conflicting source identities, escaping,
bookmarks, passive reads and permission revocation during extraction. Both local CLI
fixtures execute a real two-round Git whitespace repair in the independent Code
consumer: failed validation → successful candidate is Improved, while the successful
validation → candidate is the same carried evaluation. No paid API or live LLM was used.

Browser qualification caught automatic form recovery rewriting an approval bookmark.
The corrected handler leaves unchanged selections alone and preserves unrelated
bookmark fields on deliberate changes. A regression test and the complete browser
scenario now pass, including approval reconnect and comparison reload/mobile layout.
The final frozen candidate passed **all 28 stages and 532 suite tests**, plus two
independent consumer tests: native **247**, SDK **39**, Code **44**, dashboard **57**,
remote host **11**, dashboard host **132**, separate retention **2**. Recovery,
restore, retry, repair, scheduling, packaging and Code production release checks
passed. Chromium **151.0.7922.34** passed in **90.86 s**. Architecture remains
**62 engine / 13 product modules**, public SDK only. Final report:
`/tmp/loom-d6-comparison-verified/report.json`, source SHA-256
`a722d64358fbd0d50c8b22b0fe7d8da041ca4a5543d75325b194989905229158`.

The existing preview at `http://localhost:4115/loom` was refreshed using its unchanged
Mnesia database and inspected read-only at desktop/mobile sizes, including reload
and reconnect. Release notes correctly shows Unknown provenance for older records;
both recurring schedules remain paused and no preview runs were seeded. Manual test:
select **review → Compare evaluations → draft · Attempt 1**. Newly created local
samples show Same recorded evaluation for inherited draft checks plus the added
review panel. Expand Evaluation identities for original sources, reload the bookmark,
and choose Choose an attempt to clear it.

D6 remains open for richer environment/model attribution, remaining provider coverage,
late/corrected measurements, artifact retrieval/lifecycle and supported-scope closure.

## 2026-09-21 — D6 recorded evaluation provenance

Implemented [evaluation provenance](design/evaluation-provenance.md) on base
`ab62a2a`. Shared check panels accept a bounded optional record containing evaluator,
version, subject fingerprint, source attempt and timestamp. A collapsed Evaluation
details disclosure preserves its state across refresh, escapes host labels and
shows UTC time. Missing legacy metadata stays Unknown. Native schemas, operation
versions, authorization and gate semantics are unchanged.

Code validation records the configured-check fingerprint and tree captured after
checks, with its original attempt/time. Candidate handoff retains them; repairs
record new validation attempts. Inspection refuses a different output tree and
does not rerun checks or stamp old evidence with current configuration. Non-coding
demo drafts record their content-presence evaluation during execution; the reviewer
preserves it and records separate provenance for its own outcome. Editorial quality
remains explicitly unknown. Source IDs are host assertions, not trusted navigation
links or independent attestations. Installed evaluator/dependency versions and
continuous tree stability during checks are not claimed.

Focused dashboard, coding and LiveView checks passed, covering bounds, malformed
metadata, escaping, legacy Unknown, repaired candidate handoff, target mismatch,
passive reads and permission cleanup. Restore qualification checks exact stored
evaluation metadata across full backup/restore and abrupt reopen. The independent
consumer exercises Code provenance through the shared renderer for both local CLI
fixtures. No live provider calls or paid API use were needed.

An initial qualification was superseded when a custom-panel/disclosure ID collision
was found during review. The final candidate uses separate ID prefixes, with a
regression test. It passed **all 28 stages and 524 suite tests**, plus two independent
package-consumer tests: native **247**, SDK **39**, Code **44**, dashboard **52**,
remote host **11**, dashboard host **129**, separate retention **2**. Recovery,
restore, retry, repair, scheduling, packaging and Code production release checks
passed. Chromium **151.0.7922.34** passed in **89.61 s**, including the populated
evaluation disclosures and desktop/mobile layout. Architecture remains **62 engine
/ 13 product modules**, public SDK only. Final report:
`/tmp/loom-d6-evaluation-final/report.json`, source SHA-256
`41d67537437c1168a9c2aca592b65d6ff91e3d9517553ec85070c052bd018735`.

The preview at `http://localhost:4115/loom` was refreshed with the same Mnesia data
and inspected read-only on desktop/mobile. Existing runs show Unknown for provenance,
disclosures stay open through refresh, and both recurring schedules remain paused.
No preview runs were seeded. Manual check: **Start a sample run → draft → Product
evidence → Draft evaluation → Evaluation details**. Select `review` to compare the
inherited draft source with the separate **Recorded review → Evaluation details**.

D6 remains open for evaluation comparison and richer evaluator/environment records,
remaining provider coverage, late/corrected measurements, model attribution and
artifact retrieval/lifecycle. This provenance slice does not close the milestone.

## 2026-09-21 — D6 Claude CLI token reporting and cache-write visibility

Implemented the [Claude reporting slice](design/claude-token-reporting.md) on base
`0dd8f07`. The existing local CLI profile now extracts bounded final per-model
totals through the unchanged native measurement contract. Input includes cache
reads/writes; cache writes have a separate dashboard dimension. No per-model names,
cost estimates, assistant-message totals or main-loop-only usage are imported.
Incomplete dimensions, malformed maps, arithmetic overflow, unsupported/crash
results and ambiguous multiple terminals never become complete totals. Valid
success/selected error results report before process exit, even without activity
capture; native idempotency/conflict and authorization remain unchanged.

Six additional CLI/parser tests cover multiple models, complete-dimension rules,
normalization, zero, limits, privacy, early reporting and duplicate results. Two
dashboard component tests cover cache-write visibility without adding it to input.
The independent Code consumer now exercises both Codex and Claude executable
fixtures through native storage and the same dashboard renderer. The non-coding
manual sample emits synthetic cache writes of 7 within its existing input 123.
Browser qualification checks the new row and keyboard horizontal scrolling inside
mobile token panels. No paid model calls or live Claude sessions were used; this
does not certify a live Claude version.

The first combined run stopped at the host formatter on a new test assertion.
After formatting, the final unchanged runtime candidate passed **all 28 stages
and 517 suite tests**, plus two independent package-consumer tests: native **247**,
SDK **39**, Code **42**, dashboard **48**, remote host **11**, dashboard host **128**,
separate retention **2**. Recovery/restore/retry/repair/scheduling, packaging and the
Code production release passed. Chromium **151.0.7922.34** passed in **87.94 s**.
Architecture remains **62 engine / 13 product modules**, public SDK only. Report:
`/tmp/loom-d6-claude-usage-final/report.json`; source SHA-256
`6314465148abd1824d61c01fa25072481384f92728d8bd08fd2da11f8c72a0d0`.

The existing preview was refreshed against the same Mnesia directory and inspected
read-only at `http://localhost:4115/loom`. Older reports show Unknown for cache writes,
the workflow disclosure remains open through refresh, and mobile token tables scroll
with the keyboard without page overflow. Both recurring schedules remain paused;
no preview runs were created. Manual check: **Start a sample run → draft → Retained
token report**, then expand **Workflow token usage**. Cache-write input should be
**7**, within input **123**; cached reads **0**, output **11**, reasoning Unknown.

D6 remains open for remaining provider parsers, late/corrected reporting, model
attribution, evaluation provenance/comparison, broader artifact retrieval/lifecycle
and final milestone qualification.

## 2026-09-21 — D6 retained attempt measurements and workflow token totals

Implemented [retained attempt measurements](design/attempt-measurements.md) on
base `0be764d`. Local operations can publish one bounded absolute report through
the public SDK. Native storage uses generic counter names/units, separate current
write authority, exact running-attempt ownership, synchronous persistence and
idempotent content digests. Conflicting reports are sticky and excluded from sums.
The optional report lives outside the activity window in the existing activity
record; store schema 8 and financial settlement are unchanged. Activity appends
reread the shared row transactionally after host redaction so a report made inside
that callback cannot be overwritten.

Workflow queries include all retained attempts, including retries/repairs and
failed/uncertain work. Known sums are separate from complete totals; missing,
conflicting or pending coverage keeps totals unknown. Explicit zero and declared
non-applicability remain distinct from missing reports. Scan and integer bounds
refuse partial totals. Legacy runs are not backfilled from rolling activity.

The Code CLI adapter reports a single allowlisted Codex terminal measurement while
the process is still active, independently of activity capture. A nonzero exit
preserves received usage; ambiguous multiple turns/terminal records and incomplete
capture become unknown/conflicting. Custom agents and unsupported providers remain
unknown. Non-agent stages declare non-applicability to the configured agent token
contract, without claiming to audit arbitrary host programs. The dashboard adds
an exact-attempt **Retained token report** and collapsed **Workflow token usage**
with per-dimension coverage. Cached/reasoning counters are not added to other fields
or converted to charges.

Focused native, SDK, CLI, dashboard and live-host checks passed. The independent
Code consumer checks partial coverage; five-VM backup/restore qualification checks
exact report persistence through restore and abrupt reopen. Browser checks exercise
keyboard disclosure, live refresh, reload/reconnect and desktop/mobile layout.
All provider data came from local deterministic fixtures; no paid calls were made.

The final unchanged runtime candidate passed **all 28 qualification stages and
509 suite tests**, plus two independent package-consumer tests: native **247**,
SDK **39**, Code **36**, dashboard **46**, remote host **11**, dashboard host
**128**, separate retention **2**. Recovery, restore, retry, repair, scheduling,
packaging and the Code production release passed. Chromium **151.0.7922.34** passed
in **89.91 s**. Architecture is **62 engine / 13 product modules**, public SDK only.
The report is `/tmp/loom-d6-measurements-qualified/report.json`, source SHA-256
`c64f378eb4cefa486324eebca0821911591630104d43f2b25bd1ff45c4bdfdd7`.

Refreshed `http://localhost:4115/loom` against the same Mnesia directory and
inspected the existing Release notes run read-only. Its missing reports remain
Unknown, the disclosure stays open during refresh, and desktop/mobile panels have
padding without page overflow. Both recurring schedules remain paused; no preview
runs were seeded. Manual check: **Start a sample run → draft → Retained token
report**, then expand **Workflow token usage** below Approval history. After
draft/review finish, synthetic input/output totals are **123/11**, cached input is
**0**, and reasoning remains **Unknown**. Reload, then select `review` to inspect
its declared non-applicability.

D6 remains open for other-provider parsers, late/corrected reporting, model
attribution, evaluation provenance/comparison, broader artifact retrieval/lifecycle
and final qualification. Remote measurement submission and fleet/cohort token
aggregation are outside this slice. Retention or deletion of the entire attempt's
activity row also removes its report; this is not a permanent usage archive.

## 2026-09-21 — D6 model/tool activity and reported token usage

Implemented the [model activity slice](design/model-activity.md) on base `ae5980a`.
An optional host-owned metadata convention gives the dashboard retained
agent/model/tool event summaries and individual scoped token reports. Loom Code
adds stage/category/status metadata to allowlisted CLI events, recognizes failed
tool outcomes and accepts only bounded Codex CLI token counters. Raw commands,
reasoning text, tool payloads, provider IDs and errors stay excluded. Model labels
describe configuration, not verified provider attribution. Native schemas and
budget settlement are unchanged.

Missing usage stays Unknown, explicit zero stays zero, and reports are neither
summed nor priced. Failed CLI exits preserve earlier reported usage; the attempt's
outcome and verified budget evidence remain separate. The panel follows the exact
selected attempt, freezes on pause, survives reconnect without duplicate reports,
ignores raw-list filters and clears on step changes/read revocation. Retention gaps
and capture limits are explicit. Legacy or malformed metadata is not interpreted.

Focused component/parser and live-host checks passed. A disposable executable
ran through CLIAgent, native authorization/redaction/storage and the shared
dashboard renderer in the independent Code consumer. A non-coding process fixture
uses the same convention, explicitly labelled **Synthetic counts · no LLM**.
The first combined browser run found an assertion reading before pause was
acknowledged; the test now waits for the paused state. The standalone Chromium
rerun passed in **85.43 s**, including desktop/mobile fit and unchanged summaries
when raw activity is filtered. No paid provider calls were made.

The final unchanged candidate passed **all 28 qualification stages and 498 suite
tests**, plus two independent package-consumer tests: native **242**, SDK **37**,
Code **34**, dashboard **44**, remote host **11**, dashboard host **128**, separate
retention **2**. Recovery/restore/retry/repair/scheduling, packaging and the Code
production release passed. Chromium **151.0.7922.34** passed in **87.23 s**.
Architecture remains **61 engine / 13 product modules**, public SDK only. The
final report is `/tmp/loom-d6-model-activity-qualified/report.json`, with source
SHA-256 `9af0212b64b18719ddc791d94e7c01b9de93f07b0bd446f105ea1ea009aa3cab`.

The existing preview at `http://localhost:4115/loom` was refreshed against its same
Mnesia directory and inspected read-only. Both recurring demo schedules remained
paused, no runs were seeded, and older Release notes evidence displays unknown
tokens rather than invented values. To inspect populated data manually, use
**Start a sample run → draft → Model and tool activity**; no schedule is needed.
D6 remains open for durable provider usage receipts/totals across retries/repairs,
other-provider usage parsing, broader evaluation provenance/comparison and product
artifact lifecycle/retrieval.

## 2026-09-21 — D6 approval history and candidate navigation

Implemented the [approval navigation slice](design/approval-history.md) on base
`d3f0013`. Gate steps now expose their stable identity in every status, and the native
event query accepts an optional bounded type filter before pagination. Existing
queries/digests and stored-state schemas are unchanged. The dashboard pages retained
host decisions separately, binds bookmarks to exact sequences and shows recorded
actor, outcome, policy/revision and candidate/evidence fingerprints. Waiting approvals
link to exact candidate dependency attempts; the non-coding review exposes its
recorded demo evaluation without claiming an independent editorial assessment.

Invalid/oversized and expired bookmarks never select another record. Gate links
require exact known identities. Current state remains separate from historical
evidence; read revocation and workspace changes clear it. Native ETS/Mnesia and SDK
tests cover filtering, identity and authorization. Host tests cover real approvals,
rejections, nine-gate pagination, expired decisions and passive bookmark reads.
The isolated Code consumer explicitly rejects its candidate, renders the same
history and proves inspection leaves the rejected workflow and branches unchanged.

The final unchanged candidate passed **all 28 qualification stages and 492 suite
tests**, plus two independent package-consumer tests: native **242**, SDK **37**,
Code **32**, dashboard **40**, remote host **11**, dashboard host **128**, separate
retention **2**. Crash/restart, backup/restore, continuation, recurring scheduling,
packaging and Code production release passed. Chromium **151.0.7922.34** passed in
**85.83 s**, including keyboard candidate links, approval/rejection history,
bookmark reload/reconnect, section navigation and desktop/mobile fit. Architecture
remains **61 engine / 13 product modules**, using the public SDK boundary.

The first combined run exposed unchanged log/activity form recovery rewriting a
saved approval URL. Recovery is now a no-op for unchanged filters; regression tests
and the full browser rerun passed. The final report is
`/tmp/loom-d6-approvals-final/report.json`, with source SHA-256
`f20c3fcd6a4120dca97bcec1943c54bd4a4038ca246f71229d7f7b9cba6a2a72`.

Refreshed the existing preview and checked its completed Release notes approval
read-only, including reload/reconnect and mobile layout. No new preview runs or
model/provider calls were made; both recurring demo schedules remain paused.
Manual check: **Release notes · September → Approval history → Approved · accept**,
then **View current gate** or **View event context**. D6 remains in progress; richer
model/tool activity and usage, evaluation provenance/comparison and broader artifact
retrieval/lifecycle remain separate work. This retained-event history is not a full
durable audit archive or reconstruction from native idempotency receipts.

## 2026-09-21 — Preview recurring-demo cleanup

The user reported the run list filled with one-minute recurring demo occurrences.
Both demo schedules were already paused when inspected. Stopped the preview and
copied its complete Mnesia directory before removing 55 completed, zero-cost
`Recurring demo draft` workflows identified through their exact schedule occurrence
submissions. Removed their 55 tasks, 55 executions and 385 events through indexed
store deletion. Verified every other stored record was unchanged: 17 other runs,
instance settings, paused schedule definitions and occurrence/administration receipts
remain. This was isolated preview-fixture maintenance, not a production retention API.

Backup: `/tmp/loom-dashboard-preview-vxtyanje/mnesia-before-demo-cleanup-1789951443496934366`.
Cleanup audit: `/tmp/loom-preview-demo-cleanup.json`. Restarted the same preview URL
and verified the existing Product brief draft still displays product evidence.
Browser verification found no recurring demo runs after another 62 seconds.
The host guide now directs evidence testing to that existing run without enabling
a recurring schedule. Runtime source and the prior D6 qualification are unchanged.

## 2026-09-21 — D6 bounded product evidence inspection

Implemented D6's first [product inspection slice](design/product-inspection.md) on
base `a299492`. An optional host callback supplies bounded facts, checks, text and
diff panels for the exact selected attempt. The dashboard rejects mismatched,
malformed or oversized reports, escapes content, clears revoked evidence and
preserves disclosure state across polling. Native permission is checked before and
after extraction; hosts own product/source authorization and redaction.

Loom Code projects recorded candidate and validation evidence through the public
SDK and reads bounded diffs of immutable Git objects from a trusted repository
catalog. Tests prove working-file changes cannot retarget the diff, oversized diffs
are explicitly partial and inspection does not publish or advance the workflow.
A fresh Mix consumer executes both a real coding workflow and a non-coding draft
through the shared renderer. External diff/textconv canaries remain untouched.
Missing editorial evaluation is explicitly Unknown in the non-coding demo.

The final unchanged candidate passed **all 28 release stages and 482 suite tests**,
plus two independent package-consumer tests: native **241**, SDK **36**, Code **32**,
dashboard **38**, remote host **11**, dashboard host **123**, separate retention **1**.
Recovery, backup/restore, recurring schedules, packaging and the Code production
release passed. Chromium **151.0.7922.34** passed the desktop/mobile flow in **71.32 s**,
including keyboard disclosure persistence and product evidence layout. Architecture
checks passed for **61 engine / 13 product modules**, using only the public SDK.

Evidence: `/tmp/loom-d6-inspection-final/report.json`; stable runtime source SHA-256:
`a3d58162ef35cef0c775720540c49ec4295ebd66dadc7c4d9f1152d0fec1232d`.
The earlier run passed every stage but was intentionally superseded because CSS
changed during qualification. Visual inspection fixed an inherited definition-list
grid conflict and mobile overflow from long recurring-run IDs before the final run.
The existing preview was refreshed with its database/settings preserved, then checked
read-only on desktop and mobile. No model/provider API calls were made.

Reproduce with `python3 scripts/check_code_inspection.py` or the complete
`CHROMIUM_PATH=/path/to/chrome python3 scripts/check_d3_release.py --output /tmp/loom-d6-check`.
For a manual check, open a Product brief or Recurring demo draft run, select **draft**,
and expand **Draft text** under **Product evidence**. Wait for refresh: it stays open.
D6 remains in progress; evaluation/human-decision navigation, richer model/tool usage
and broader artifact retrieval/lifecycle are separate remaining slices.

## 2026-09-21 — D5 closure and scope audit

Closed D5 for the [bounded single-owner profile](d5-qualification.md) on committed
implementation `63f47737fd10977002d326d2e60c3abceb2fcf63`. The acceptance audit mapped
bulk idempotency, frozen filtered targets, explicit runtime controls, recurring
occurrence recovery, authority, upgrades and lifecycle boundaries to existing
native/SDK/host/browser and multi-VM fixtures. No runtime acceptance gap was found
within the documented profile.

Verified every stage in `/tmp/loom-d5-schedules-dashboard-qualified/report.json`
passed and that its before/after source fingerprint still matches the committed
implementation: `4a846bb116b3cb598d4d5265d7d14bad8b80ed38728e32b7f9c0c603114bfc11`.
The evidence remains **27 stages, 470 suite tests plus two package-consumer tests**.
No runtime source or assets changed, so the already passing suites were not rerun.
The closure's documentation links, whitespace and source-identity checks passed.

Added the D5 acceptance/limits/reproduction record; corrected current guides that
still described delivered dashboard, reconciliation, bulk, capacity, budget and
schedule features as future work. Kept dated historical validation records intact.
The backup guide now explicitly covers recurring pending intents: pause alone
cannot stop a claimed occurrence; take a paused/quiescent checkpoint and hold
`run_schedule`/`trigger_schedule` authority closed during restore validation.
Denied pending submissions may become blocked and do not retry when grants return.
Already-created workflows can be acknowledged without resubmission.

D6 is the next milestone, beginning with bounded host-owned artifact/evaluation
inspection shared by Loom Code and a non-coding fixture. No preview data was changed,
no server restart was needed and no provider calls were made for this audit.

## 2026-09-21 — D5 dashboard recurring schedule controls

Implemented the opt-in **Schedules** page on base `8ceb514`. Hosts provide a
bounded approved workflow-template catalog and separate read/create/change/trigger
capabilities. Creation freezes the template and instance/context binding, defaults
to paused, validates fixed UTC timing and requires an explicit reviewed reason.
Pause/resume and manual triggers bind exact native revisions. The asynchronous
worker rechecks current host access and native permissions; schedule observations,
receipt bookmarks, reload and reconnect never dispatch work.

Current schedule state, historical receipts and paged occurrence outcomes have
separate padded cards. Workflow links require normal read permission. Workspace
changes clear pending drafts/callers; uncertain callers permit only an explicit
identical retry. Grace input is hidden when the coalesce policy makes it irrelevant.
Fifteen host tests cover creation, real manual work, state changes, stale revisions,
malformed fields/catalogs, template changes, host/native revocation, actor and scope
isolation, pagination, single-flight dispatch, caller loss and passive recovery.
The browser exposed untouched-input metadata from LiveView; normalization and a
regression assertion now preserve those form changes while rejecting forged commands.

The unchanged candidate passed **all 27 release stages and 470 suite tests**, plus
two independent package-consumer tests: native **241**, SDK **36**, Code **30**,
dashboard **33**, remote host **11**, dashboard host **118**, separate retention **1**.
Crash/restart, backup/restore, retry, repair, four-VM recurring scheduling, remote
recovery, packaging and the Code production release passed. Chromium
**151.0.7922.34** passed the full desktop/mobile flow in **82.32 s**, including paused
creation, one manual occurrence, one automatic occurrence, pause, linked runs,
historical receipt reload/reconnect and workspace isolation. Architecture remains
**61 engine / 12 product modules**; xref has **150 unused exports**, no undefined calls.
Formatting, whitespace and changed-document relative links passed.

Evidence: `/tmp/loom-d5-schedules-dashboard-qualified/report.json`, source SHA-256
`4a846bb116b3cb598d4d5265d7d14bad8b80ed38728e32b7f9c0c603114bfc11`.
Qualification used disposable local stores and deterministic operations, with no
provider calls. The user's existing `http://localhost:4115/loom` preview was then
available with the updated code and its preserved database/settings; separate visual
inspection opened only unconfirmed drafts. No test schedules were submitted there.

To inspect manually, open `/loom/schedules`, create a paused **Demo draft · local
fixture** schedule, close its receipt and confirm **Trigger now**. Inspect occurrence
history and **View run**. **Resume schedule** enables automatic slots; **Pause
schedule** stops future claims. D5's combined scope/qualification audit remains next;
calendar/cron, local-calendar/DST rules, deletion and expiry remain outside this
fixed-interval profile.

## 2026-09-21 — D5 recurring workflow schedule foundation

Implemented the [recurring schedule contract](design/recurring-schedules.md) on base
`2f4f211`. Native/SDK controls create immutable scoped workflow templates on fixed
UTC intervals, pause/resume at exact revisions and accept explicit manual triggers.
Separate management, automatic execution, manual triggering and read permissions
supplement normal submission/operation authority. Automatic runs retain the creating
actor's context and resolve current grants; manual runs use the triggering actor.

The local recovery owner atomically advances the due cursor with an occurrence
intent before submission. Deterministic submission identity closes both crash
windows: pending intent survives loss before submission, and a created workflow is
observed after loss before occurrence acknowledgement without being submitted again.
Skip/coalesce policy bounds missed-run admission, records missed counts and preserves
the fixed cadence. Pause preserves already claimed occurrences and workflows. Query
pages and exact command receipt replay create no work; workflow links require normal
read authority. The supported catalog is at most 128 schedules per instance, with
16 processed per discovery pass, retained history/receipts and no delete/expiry API.

Mnesia schema 8 fences older writers that omit schedules. Nonempty schema-4/5/6/7
upgrades retain a pre-migration backup and preserve limits, receipts, accounting and
index readiness. Generic import recognizes schema-8 targets under existing rules.
Ten native schedule tests plus one schema-7 migration/restore test cover validation,
time boundaries, scope/authority, exact receipts, competing revisions, automatic and
manual behavior, both owner-loss windows and retained settings. Two SDK tests execute
actual deterministic workflows, inspect paged history and qualify paused creation,
manual triggers and automatic coalescing.

The new four-VM fixture uses three abrupt exits and full backup/restore. It stops
before submission and holds a Mnesia schedule-row lock after workflow creation to
prevent occurrence acknowledgement. Recovery observes that workflow even with submit
authority revoked. Restore retains paused state, occurrences and original receipts,
while losing commands newer than its recovery point. During fixture development,
namespace scans were replaced with exact-key reads to avoid waiting on the deliberate
write-lock barrier, and restore now waits for the scoped tables before recreating
them. The final fixture passed independently and in the integrated release run.

The unchanged candidate passed **all 27 release stages and 455 suite tests**, plus
two independent package-consumer tests: native **241**, SDK **36**, Code **30**,
dashboard **33**, remote host **11**, dashboard host **103**, separate retention **1**.
Existing crash/restart, backup/restore, retry, scheduled retry, repair, remote recovery,
packaging and Code production release passed. The recurring four-VM stage took
**8.79 s**; desktop/mobile Chromium **151.0.7922.34** passed in **78.11 s**. Architecture
is **61 engine / 12 product modules**; xref reports **150 unused exports**, no undefined
calls. Formatting, whitespace and changed-document relative-link checks passed.

Evidence: `/tmp/loom-d5-recurring-qualified/report.json`, source SHA-256
`86175d5656e5be042137fa984ffc678878a498178afc078b258cb661ac2bab4e`.
All fixtures use disposable local stores and no provider calls; existing user previews
were not contacted or restarted. To reproduce scheduling recovery from the repository
root, run `python3 scripts/check_host_recurring_schedule.py`; it prints four PASS
boundaries and a final JSON passed result.

D5 remains in progress. Next is opt-in dashboard schedule management, explicit
manual-trigger previews and occurrence history. Calendar/cron and local-timezone/DST
rules remain outside this fixed-UTC-interval profile. No distributed ownership,
partial schedule restore, receipt expiry or fleet throughput qualification is claimed.

## 2026-09-21 — D5 dashboard instance budget editor

Implemented the [dashboard budget contract](design/runtime-budget.md#dashboard-contract)
on base `20272e1`. A separate instance-administrator panel offers finite microunit
ceilings and explicit Disabled mode, with required reasons, frozen revision/instance
previews and saved creator/scoped receipts. Disabled hides the numeric field and
label while preserving its draft value. Zero, disabled accounting, continuation
compatibility and unknown history are explained before confirmation.

The asynchronous command rechecks current host binding and authority; native budget
observation and management remain separate permissions. Stale previews reject without
retargeting. Workspace/access changes clear pending drafts and ignore late results.
Worker, admission and budget drafts/receipt links remain independent. Historical
receipt links, reload and reconnect never submit commands; interrupted requests permit
only explicit identical retry while their command remains locally retained.

One package opt-in test and fourteen host tests cover authority, numeric bounds,
forged browser identity, frozen drafts, stale changes, disabled-field visibility,
shared/isolated instances, independent controls, caller loss and passive receipt
recovery. A real cost-bearing workflow is denied after a confirmed zero budget and
remains failed after the ceiling is raised. The initial focused run needed its
assertion corrected to use the public attempt `budget` projection; all fourteen
then passed. Chromium adds finite/zero/disabled previews, restored finite draft
values, keyboard confirmation, mobile overflow checks and passive historical receipts.
Desktop and mobile screenshots were also visually reviewed.

The unchanged candidate passed **all 26 release stages and 442 suite tests**, plus
two independent package-consumer tests: native **230**, SDK **34**, Code **30**,
dashboard **33**, remote host **11**, dashboard host **103**, separate retention **1**.
Crash recovery, backup/restore, retry, scheduled retry, repair, remote recovery,
package consumers and Code production release passed. Desktop/mobile Chromium
**151.0.7922.34** passed in **77.30 s**. Architecture remains **59 engine / 12 product
modules**; xref reports **143 unused exports**, no undefined calls. Formatting and
whitespace checks passed; changed-document relative links were checked.

Evidence: `/tmp/loom-d5-budget-dashboard-qualified/report.json`, source SHA-256
`3ce34fb194b5bfb244425fd63d1121b969bf44d7ff508f64974241baf25e1164`.
Browser logs and desktop/mobile screenshots are beside the report. Qualification
used disposable local stores; existing user previews were not contacted or restarted.
No paid provider was invoked. D5 remains in progress; recurring schedules are next.

## 2026-09-20 — D5 runtime instance budget administration

Implemented the [runtime budget contract](design/runtime-budget.md) on base `72668e9`
plus the already-qualified outstanding-admission dashboard editor. Native/SDK APIs
expose revision-bound cumulative microunit changes with separate `manage_budget`
and `observe_budget` authority, required reasons and immutable creator/scoped receipts.
Budget administration is independent of worker slots, operation reservations and
usage settlement/correction. Zero retains its accounting meaning; explicit disabled
mode bypasses new budget checks without erasing earlier accounting.

Admissions read the durable setting in the reservation transaction, including when
disabled. The owner rechecks management authority after waiting on its setting lock.
Existing coordinators observe new limits; queued reservations survive reductions.
Original budgeted attempts can still settle while disabled. Re-enabling retains
charges, corrections and unknown reservations, and refuses unaccounted history.
Numeric changes preserve continuation compatibility; enabled/disabled changes keep
the pinned-mode check. Persisted settings override changed startup defaults.

Mnesia schema 7 fences writers that ignore runtime budget settings. Nonempty
schema-4/5/6 upgrades retain a pre-migration backup; worker/admission settings and
receipts, accounting records and index readiness survive. Import accepts schema-7
targets with the existing empty/readiness rules. An initial broader test run found
that legacy-import fixture construction attempted to read a live setting before
an instance existed. The workflow builder remains pure; runtime submission resolves
its current budget mode before building, and continuation checks resolve it afresh.
The corrected import tests, including their abrupt-VM fixture, passed. The first
combined run also required three older worker-control count assertions to include
the newly persisted budget setting; the corrected worker tests passed. A later
combined run exposed a bulk-retry restore fixture race between its event snapshot
and the coordinator’s final recovery update. The fixture now drains recovery and
coordinator bootstrap before asserting that receipt replay adds no events.

Ten new native budget tests, one schema-6 migration/restore test and three SDK tests
cover exact receipts/identity, independent controls, competing admissions/commands,
disabled-admission ordering, zero-cost work, workflow ceilings, unknown accounting,
corrected charges/overruns, current authority after waits, lost callers and restart.
Three VMs qualify abrupt acknowledgement, changed boot defaults, retained charges
and reservations, and a full backup restore. SDK tests exercise real queued/running
workflows, settlement while disabled and mode compatibility. The existing D3 upgrade
fixture now verifies that startup changes cannot override a persisted disabled mode.

The unchanged final candidate passed **all 26 release stages and 427 suite tests**,
plus two independent package-consumer tests. Native **230**, SDK **34**, Code **30**,
dashboard **32**, remote host **11**, dashboard host **89**, separate retention **1**.
Crash recovery, backup/restore, retry, scheduled retry, repair, authenticated remote
recovery, package consumers and Code release passed. Desktop/mobile Chromium
**151.0.7922.34** passed in **71.58 s**. Architecture is **59 engine / 12 product
modules**; xref reports **143 unused exports**, no undefined calls. Formatting,
whitespace and 268 local documentation links passed.

Evidence: `/tmp/loom-d5-budget-qualified-stable/report.json`, source SHA-256
`352a380a4e2b9ccd2cc4bddbd3d5d8966b2811dab94bf8c3784a2b797c98cbf1`. Browser logs and desktop/mobile screenshots are beside the report.

D5 remains in progress. Next is the separately opted-in dashboard budget editor,
then recurring schedules. Existing user previews were not contacted or restarted.
Fixtures remain local and deterministic, with no paid providers. No accounting reset,
legacy invoice import, denomination change, new telemetry series or fleet-scale
throughput qualification is included.

## 2026-09-20 — D5 dashboard outstanding-operation admission controls

Implemented the [dashboard admission contract](design/runtime-outstanding-capacity.md#dashboard-contract)
on top of `72668e9`. Hosts independently opt into `outstanding_capacity_actions/1`
and authorize `:set_outstanding_capacity` as instance administration. Runs now
provides finite, zero and explicit unlimited choices, a required reason, frozen
instance/revision previews and asynchronous confirmation with fresh authority.
Closing admission preserves existing reservations and already admitted queued work;
newly ready operations fail admission. Reopening does not retry denied work.

Admission and worker controls keep independent drafts, revisions and saved URL
parameters. Fields survive live refresh and filters. Stale previews reject without
retargeting. Workspace/access changes clear drafts; observation revocation removes
receipts too. Saved `outstanding` links only read creator/scoped historical receipts,
shown separately from the current setting. Interrupted local requests can explicitly
retry an identical retained command; remounts never reconstruct or resubmit one.

Thirteen new host tests and one package opt-in test cover finite/zero/unlimited
validation, frozen identities, current host/native/observation permissions, shared
versus separate instances, worker-control independence, stale revisions, passive
receipt links, single-flight workers, interrupted callers and workspace changes.
A real workflow submitted after UI closure is denied; reopening leaves it failed.
The focused Chromium run passed keyboard confirmation, preserved form fields,
finite/closed/unlimited changes and passive historical receipt reload/reconnect.
Desktop/mobile screenshot review confirmed readable padding and no horizontal overflow.

The unchanged candidate passed **all 26 release stages and 413 suite tests**,
plus two independent package-consumer tests. Native **219**, SDK **31**, Code **30**,
dashboard **32**, remote host **11**, dashboard host **89**, separate retention **1**.
Crash recovery, backup/restore, retry, scheduled retry, repair, authenticated remote
recovery, package consumers and Code release passed. Desktop/mobile Chromium
**151.0.7922.34** passed in **73.45 s**. Architecture remains **58 engine / 12 product
modules**; xref reports **140 unused exports**, no undefined calls. Formatting,
whitespace and modified documentation links passed.

Evidence: `/tmp/loom-d5-outstanding-ui-qualified/report.json`, source SHA-256
`491661076cc97daeb07095b199699d815313f225b1da09d606ad74db26a0c439`.
Desktop/mobile screenshots are saved beside the report as
`dashboard-outstanding-{preview,receipt}{,-mobile}.png`, with an additional form
screenshot. The user's running preview was not contacted or restarted.

D5 remains in progress. Next is runtime budget administration, then recurring
schedules with durable ownership, timezone/misfire rules and idempotent occurrences.
All checks use disposable local fixtures and no paid providers. This slice adds no
storage migration, new telemetry series or broader fleet-scale qualification.

## 2026-09-20 — D5 runtime outstanding-operation admission controls

Implemented the [runtime outstanding-capacity contract](design/runtime-outstanding-capacity.md)
on top of `f216b60`. Native and SDK APIs expose revision-bound changes to the shared
operation admission ceiling, with a required reason, separate instance administration
permission and immutable creator/scoped receipts. Zero closes new admissions;
already admitted queued, active and unresolved remote work retain their reservations.
Reopening does not retry denied work. Worker limits and budget accounting stay separate.

Schedulers now read the persisted setting inside the reservation transaction,
including coordinators started before the change. Commands lock the same setting
and recheck authority after waiting for the lock. Current reservation projections
observe it with their attempt snapshot. Historical admission limits remain intact.
Stored settings override later boot defaults; replay never reapplies an old limit.

Mnesia schema 6 fences binaries that use startup-only admission configuration.
Quiescent schema-4/5 upgrades retain a pre-migration backup and preserve existing
workflows, worker settings/receipts and index readiness. Import now accepts schema-6
targets with unchanged empty/readiness rules. Three VMs qualify abrupt closure,
changed boot defaults, retained reservations and a full backup restore.

Eight new native tests, a schema-5 migration/restore test, one SDK workflow test
and one dashboard-host observation test cover strict fields, actor/scope isolation,
worker-control independence, concurrent revisions, admission/close ordering, last-slot
races, legacy reservations, current permission after owner/store waits, lost callers,
restart and unsupported settings. The SDK proves that an existing queued reservation
still executes while a running workflow's next operation is denied. The dashboard
shows the shared current ceiling without changing its worker controls.

The unchanged candidate passed **all 26 release stages and 399 suite tests**,
plus two independent package-consumer tests. Native **219**, SDK **31**, Code **30**,
dashboard **31**, remote host **11**, dashboard host **76**, separate retention **1**.
Crash recovery, backup/restore, retry, scheduled retry, repair, authenticated remote
recovery, package consumers and Code release passed. Desktop/mobile Chromium
**151.0.7922.34** passed in **58.38 s**. Architecture is **58 engine / 12 product
modules**; xref reports **140 unused exports**, no undefined calls. Formatting,
whitespace and modified documentation links passed.

Evidence: `/tmp/loom-d5-outstanding-qualified/report.json`, source SHA-256
`b811da9dde80dedf34a598655abd4a19b6d1c2dbdea329fdaffa064aad4bd2be`. All fixtures used disposable data; the running user preview was not contacted.

D5 remains in progress. The next slice is an opt-in dashboard editor for this
separate admission limit. Runtime budget administration and recurring schedules
remain open. No paid providers, new telemetry series, distributed-ownership claim
or new fleet-throughput measurement are included.

## 2026-09-20 — D5 dashboard local worker capacity controls

Implemented the [dashboard capacity contract](design/runtime-capacity.md#dashboard-contract)
on top of `0489d21`. Hosts separately opt into `capacity_actions/1` and authorize
`:set_capacity` as an instance administration action. The Runs page freezes the
instance/revision, requires a worker limit and reason, previews the exact change,
and submits asynchronously with fresh host binding and native authority. Zero
pauses new starts; active work, admission and remote-work semantics remain unchanged.

Saved `capacity` links only read creator/scope-bound receipts. Historical changes
are shown separately from the current limit. Stale previews reject without automatic
retargeting; interrupted local callers can explicitly retry the identical command.
Remounts cannot reconstruct missing commands. Workspace/access changes discard
unconfirmed state, and observation revocation clears drafts and receipts. Legacy
hosts gain no capacity controls through existing workflow or bulk opt-in.

Ten new host tests and one package opt-in test cover input/identity boundaries,
shared versus separate instances, pause/resume, historical and missing receipts,
stale previews across filters, live form drafts, current permissions, single-flight
workers, interrupted callers and workspace changes. The first focused browser run
caught a numeric draft resetting on refresh after focus moved to the reason field;
explicit form-change state now preserves both inputs. The corrected browser suite
passed keyboard confirmation, pause/resume, passive historical receipt reload and
reconnect, and desktop/mobile overflow checks. Screenshot review also removed
unintended whitespace in the revision/receipt layout.

The unchanged final candidate passed **all 26 release stages and 388 suite tests**,
plus two independent package-consumer tests. Native **210**, SDK **30**, Code **30**,
dashboard **31**, remote host **11**, dashboard host **75**, separate retention **1**.
Crash recovery, backup/restore, retry, scheduled retry, repair, authenticated remote
recovery, package consumers and Code release passed. Desktop/mobile Chromium
**151.0.7922.34** passed in **58.65 s**. Architecture remains **57 engine / 12 product
modules**; xref reports **137 unused exports**, no undefined calls. Formatting,
whitespace and modified documentation links passed.

Evidence: `/tmp/loom-d5-capacity-ui-qualified/report.json`, source SHA-256
`5f6d438236bac0098c2a74f1df8517ce131071d39c72d6b0d1dd9e495395ff32`.
Final desktop/mobile screenshots are saved beside the report as
`dashboard-capacity-{preview,receipt}{,-mobile}.png`. All fixtures used disposable
data, separate from the user's running preview.

D5 remains in progress. Runtime outstanding/budget limits and recurring scheduling
need their own contracts and implementation. This slice adds no paid provider calls,
no new telemetry series and no fleet-scale throughput claim.

## 2026-09-20 — D5 runtime local worker capacity APIs

Implemented [runtime local worker capacity](design/runtime-capacity.md) on top of
`84e8922`. Native `set_capacity`, `capacity` and `capacity_result` APIs and SDK
facades/builders expose an exact revision, reason and command ID for the shared
0..1024 worker ceiling. Zero pauses new starts, lower limits drain active work,
and increases dispatch eligible queued work. Release and owner-death paths now
respect the lowered ceiling. Existing workflow admission, deadlines, reservations,
budgets and remote work keep their semantics.

The capacity owner checks current instance-wide administration authority before
commit and on replay. Settings and receipts commit atomically; old receipt replay
never reapplies its previous limit. Creator/scope-bound reads are passive. A
persisted setting takes precedence over changed boot defaults. Mnesia schema 5
fences older binaries from bypassing a persisted pause; migration preserves the
existing indexes/workflows/bulk receipts with a pre-upgrade backup. Offline import
now recognizes schema-5 targets and still requires readiness and empty destinations.

Eight new native capacity tests, one store upgrade/restore test and one SDK test
cover strict validation, stale/concurrent edits, actor/scope identity, current
permission after queuing, lost callers, pause/drain/resume, owner restart and
unknown settings. Three VMs qualify an abrupt accepted pause, changed boot defaults,
a later full backup restore and immutable older receipt replay. The SDK fixture
pauses and resumes a real deterministic workflow without repeated execution.

The unchanged final candidate passed **all 26 release stages and 377 suite tests**,
plus two independent package-consumer tests. Native **210**, SDK **30**, Code **30**,
dashboard **30**, remote host **11**, dashboard host **65**, separate retention **1**.
Crash recovery, backup/restore, retry, scheduled retry, repair, authenticated remote
recovery, package consumers and Code release passed. Desktop/mobile Chromium
**151.0.7922.34** passed in **76.99 s**. Architecture is **57 engine / 12 product
modules**; xref reports **137 unused exports**, no undefined calls. Formatting,
whitespace and modified documentation links passed.

Evidence: `/tmp/loom-d5-capacity-qualified/report.json`, source SHA-256
`d05f504eaa6a826beb78c20f173120dc44b78db6719a488ee0ad09ee67417343`.

The first native run exposed import's older schema allowlist and an overly broad
mailbox assertion in the new drain test. Import now checks schema 5 with the same
readiness requirements; the drain assertion checks only its own lease references.
The compatibility suite then passed before the final combined run.

This candidate also includes the reviewed continuation/retry-schedule panel padding
fix. Desktop/mobile checks on the live preview verified 22/16 px horizontal padding,
a 16 px panel-to-actions gap and no horizontal overflow. The full release browser
run uses fresh fixtures, separate from the user's preview database.

D5 remains in progress. Next: opt-in dashboard capacity editing with exact instance
and revision confirmation. Other runtime limits and recurring schedules still need
separate contracts. This slice makes no new fleet-scale throughput claim and adds
no paid provider calls or telemetry series.

## 2026-09-20 — D5 dashboard bulk retries

Implemented the [bulk retry dashboard contract](design/bulk-retry.md#dashboard-contract)
on top of `86f8237`. Hosts separately opt into `:retry`, authorize the frozen batch
with `:bulk_retry`, and offer per-run retry capability. The Runs list selects up
to 20 verified retry candidates, previews each exact revision/step/original attempt,
requires a reason and dispatches asynchronously. Filters preserve selection;
operation/workspace changes clear unconfirmed decisions. Stale revisions reject
individually. Saved receipts preserve their operation and attempt identity, and
pending continuation requires an explicit action with current authority.

Five new host tests and the updated retry bookmark test cover unverified and
scheduled-attempt exclusion, operation changes, exact preview across filters,
stale partial outcomes, host/native/read revocation, worker reauthorization,
cancellation-only host compatibility, passive pending receipts, explicit continuation
and withheld outcomes. Existing cancellation tests remain in place. Two local demo
fixtures support desktop/mobile browser checks for exact preview, reason preservation,
keyboard confirmation and passive retry receipt reconnect/reload. No paid providers
are used.

The unchanged final candidate passed **all 26 release stages and 367 suite tests**,
plus two independent package-consumer tests. Native **201**, SDK **29**, Code **30**,
dashboard **30**, remote host **11**, dashboard host **65**, separate retention **1**.
Crash recovery, full backup/restore, retry, scheduled retry, repair, authenticated
remote recovery, package consumers and Code release passed. Desktop/mobile Chromium
**151.0.7922.34** passed in **63.50 s**; retry preview/results fit the mobile viewport.
Architecture remains **56 engine / 12 product modules**; xref reports **134 unused
exports**, no undefined calls. Formatting, whitespace and modified documentation
links passed.

Evidence: `/tmp/loom-d5-bulk-retry-ui-final/report.json`, source SHA-256
`bc3e9b49504eaf5b005b64c59f248ba7361b4455523ec2c5e6a886e26e9107eb`.

The first combined run passed the suites, recovery and packaging checks but the
new browser scenario sampled a run ID before LiveView's URL patch completed. The
browser harness now waits for run navigation before storing that ID; final release
evidence recorded here uses the unchanged final source, including the strengthened
cancellation-only host compatibility assertion.

D5 remains in progress. Next: authorized runtime capacity commands; recurring
schedules still need durable ownership, timezone/misfire policy and occurrence IDs.
Retry-mode candidate/selection reads are bounded, but the earlier D4 load matrix
is not a measurement of this added work.

## 2026-09-20 — D5 native and SDK bulk retries

Implemented [bounded bulk retries](design/bulk-retry.md) on top of `7f041bc`.
`loom_control:bulk_retry/3`, `Loom.bulk_retry/3` and the snapshot builder bind
1..20 distinct workflows to their exact reviewed revisions, steps and original
attempts. Shared batch dispatch preserves immutable identity, per-item outcomes,
creator/scope isolation and explicit continuation. Each item uses the existing
verified retry path, including current authority, evidence, schedule ownership,
limits, admission and dispatch checks. The reason is retained in batch audit;
workflow input and original deadlines are preserved.

Cancellation manifests keep internal version 1 and their existing hashes/child
IDs. Retry manifests use version 2 with explicit operation identity; unknown
version/operation pairs fail closed and cross-operation command-ID reuse conflicts.
Physical schema remains 4. The cancellation dashboard rejects retry bookmarks
instead of reconstructing them as cancellation commands. Retry dashboard controls
remain the next slice.

Eight new native tests cover protocol bounds and injected fields, mixed outcomes,
exact replay/binding, unverified or missing attempts, pending-schedule exclusion,
root/item/read revocation, concurrent callers, legacy/future stored formats and
interruption between retry commit and batch recording. Three disposable VMs reopen
and restore that gap: both attempts remain, the run stays suspended, and receipt
replay does not repeat admission or activation. One SDK test covers builder/API
replay and retained attempts/deadlines. One host test proves retry bookmarks cannot
dispatch through cancellation controls.

The final unchanged candidate passed **all 26 release stages and 362 suite tests**,
plus two independent package-consumer tests. Native **201**, SDK **29**, Code **30**,
dashboard **30**, remote host **11**, dashboard host **60**, separate retention **1**.
Crash recovery, full backup/restore, retry, scheduled retry, repair, authenticated
remote recovery, both package checks and Code release passed. Desktop/mobile
Chromium **151.0.7922.34** passed in **60.11 s**. Architecture remains **56 engine /
12 product modules**; fresh xref reports **134 unused exports**, no undefined calls.
Formatting, whitespace and modified documentation links passed.

Evidence: `/tmp/loom-d5-bulk-retry-final/report.json`, source SHA-256
`d2c180a0615ed7092f94280d739b9c067558953ec8cb060642b9c48854ebab2c`.
The runner verified the same source fingerprint before and after qualification.
The earlier `/tmp/loom-d5-bulk-retry-qualified` passed all suite/package/recovery
checks but failed the existing activity reconnect browser check: it disconnected
before the resume URL patch reached the client, then reopened the paused URL.
The browser fixture now waits for the acknowledged follow URL and rendered follow
state before disconnecting. Its original 12-entry completeness/order assertions
and timeout remain unchanged; the final combined run above passed them.

**D5 remains in progress.** Retry-specific dashboard selection/confirmation is next;
runtime capacity commands and recurring schedules remain open. Accepted retry
receipts confirm admission, not dispatch or successful execution. The one-second
batch budget is checked between items; an individual retry retains its existing
30-second timeout. No automatic batch resume, retention expiry, distributed owner
qualification or new telemetry series was added. D4's load matrix was not rerun.
All fixtures were local and deterministic, with no LLM providers, commit, push or
public package publication.

## 2026-09-20 — D5 dashboard bulk cancellation

Implemented the dashboard slice of [bulk cancellation](design/bulk-cancellation.md)
on top of `c8da05d`. Hosts explicitly opt into `bulk_actions/1` and authorize the
whole server-built command with `authorize_action(:bulk_cancel, ...)`. The example
host enables these controls; existing integrations keep their previous behavior.

Operators can select up to 20 exact run revisions across pages and filters, review
every target and enter a reason. Selection and confirmation remain server-owned.
One asynchronous worker per LiveView dispatches the frozen command after fresh
session/UI authority checks; native per-item authorization remains authoritative.
Duplicate submissions do not create another worker. Workspace/access changes clear
selection, stop the local task and discard late responses without claiming to undo
an already committed cancellation.

The resulting `batch` bookmark reads creator/scoped native receipts on refresh,
reconnect and reload. It never dispatches automatically. Explicit continuation
preserves the original identity, reason and targets and checks current UI permission
for unresolved targets; completed items need not offer cancellation again. Outcomes
are re-read with current authority rather than rendered directly from worker replies.
Unreadable outcomes are withheld; closing the panel preserves its durable receipt.

Seven host tests cover cross-page bounds, filters, forged IDs/revisions, blank
reasons, mixed stale/accepted results, duplicate confirmation, current host/native
authority, read revocation, asynchronous responsiveness, workspace cleanup, pending
reconnect/continuation, withheld outcomes and receipt retention. One dashboard test
covers explicit opt-in and malformed/failed host callbacks. Chromium exercises
keyboard selection/confirmation, mobile preview/results, reason persistence across
refresh, filter-independent targets and passive reconnect/reload. Mobile screenshots
were visually inspected. A final refinement suppresses an unavailable-receipt notice
while an asynchronous request is still starting; the blocked-worker test covers it.

The final unchanged candidate passed **all 26 release stages and 352 suite tests**,
plus two independent package-consumer tests. Native **193**, SDK **28**, Code **30**,
dashboard **30**, remote host **11**, dashboard host **59**, separate retention **1**.
Crash recovery, backup/restore, retry, scheduled retry, repair, authenticated remote
recovery, both package checks and Code release passed. Chromium **151.0.7922.34**
passed in **52.87 s**. Architecture remains **56 engine / 12 product modules**;
fresh xref reports **134 unused exports**, no undefined calls. Formatting,
whitespace and local documentation links passed; packaged CSS was rebuilt.

Evidence: `/tmp/loom-d5-bulk-ui-final/report.json`, source SHA-256
`f0b8618f4f10ee4f4ff105077c0df7b625b54d4752d696fc805b08a9d1b08076`.
The runner verified the same fingerprint before and after qualification. The earlier
`/tmp/loom-d5-bulk-ui-qualified` run also passed before the waiting-message refinement;
the final report above qualifies the final working-tree source.

**D5 remains in progress:** bounded bulk retry semantics are next; runtime capacity
commands and recurring schedules remain open. No batch-history catalog, receipt
expiry or automatic continuation was added. Nonempty selections add up to 20 public
workflow reads per refresh for current visibility, and open batches add a receipt
read. D4's concurrent-load matrix was not rerun and does not establish the cost of
those additional reads. All fixtures were local and deterministic; no LLM providers,
commit, push or public package publication were used.

## 2026-09-20 — D5 native and SDK bulk cancellation

Implemented the first [bulk cancellation slice](design/bulk-cancellation.md) on
top of `994a7e0`. Native and SDK commands bind 1..20 exact reviewed workflow
revisions and a nonblank reason to an immutable, scoped, actor-owned batch.
Each item uses existing cancellation authority, revision checks and durable
receipts. Partial outcomes remain inspectable; identical explicit resubmission
continues pending items. There is no automatic background resume.

Seven new native tests cover protocol bounds, mixed outcomes, immutable/reordered
replay, scope/instance/actor isolation, revoked authority, concurrent callers,
partial continuation and interruption between cancellation commit and recording
its batch outcome. Three disposable VMs qualify abrupt Mnesia reopen and full
backup restore of that receipt gap without duplicate workflow transitions. One
new SDK test exercises the builder and both public APIs. Fixtures use ETS/Mnesia
and local deterministic operations; no LLM providers are called.

The unchanged candidate passed **all 26 combined release stages and 344 suite
tests**, plus two independent package-consumer tests. Native **193**, SDK **28**,
Code **30**, dashboard **29**, remote host **11**, dashboard host **52**, separate
retention **1**. Crash recovery, full restore, retry, scheduled retry, repair,
authenticated remote recovery, both package checks and Code release passed.
Desktop/mobile Chromium passed in **30.88 s**. Architecture reports **56 engine /
12 product modules**; fresh xref reports **134 unused exports**, no undefined calls.
Formatting, whitespace and local documentation links passed.

Evidence: `/tmp/loom-d5-bulk-qualified/report.json`, source SHA-256
`57feb65006c84ce71ee6e6d0a75ca1138ef1f838f67e92007610f1ae23da66e5`.
The runner verified the source fingerprint before and after qualification.
The earlier focused native/SDK and pending-resume checks also passed; the combined
run above qualifies the final source. D4's load matrix was not rerun for this slice.

**D5 remains in progress.** Dashboard selection, preview, confirmation and bounded
asynchronous dispatch are next. Batch records use an additive namespace within
the existing schema-4 scoped table and have no expiry API. The single active local
owner profile remains the supported boundary; the one-second batch budget is
checked between items, not a hard timeout for an in-flight cancellation. Accepted
cancellation does not prove an external effect stopped. Bulk retries, runtime
capacity changes and recurring scheduling remain separate work. No commit, push
or public package publication is part of this qualification.

## 2026-09-19 — D4 concurrent dashboard and executor qualification

Implemented the [concurrent load runner](design/dashboard-load-qualification.md)
on top of `ce89316`. Fresh Mnesia profiles seed 100/1,000 primary runs plus 10%
foreign-resource history, run four SDK readers and offer 80 new workflows at four
per second through four local workers. Real Chromium sessions exercise lists,
search and watched approval-gate details. All writes use the public SDK and local
deterministic fixtures; no paid providers or existing preview stores are used.

The workload exposed excessive idle workflow heaps, exclusive query locks,
repeated full-instance scans during workflow polling, event-payload copying and
per-record lock traffic. Idle native processes now hibernate; coherent queries use
shared locks, with bulk snapshots holding one shared physical-table lock. Workflow
snapshots use indexed attempts and exact tasks, reuse their records for continuation
projections, and retain legacy/oversized fallbacks. Event selection filters before
copying payloads while preserving staged writes. Write acknowledgements and schema 4
remain unchanged. Shared physical tables do not provide instance performance isolation.

Four new native tests cover idle wake-up/receipt replay, simultaneous coherent
readers versus a writer, read-mode exception/nesting cleanup and scoped event
ordering/staged writes. Existing workflow tests passed after indexed polling.
The final complete load matrix passed:

| Primary runs / browser viewers | List p95 | History p95 | Completion p95 | Search p95 | Render p95 | Sampled active VM peak |
| --- | --- | --- | --- | --- | --- | --- |
| 100 / 1 | 28.5 ms | 5.8 ms | 829 ms | 349 ms | 2.3 ms | 174.0 MiB |
| 1,000 / 0 | 190.7 ms | 37.6 ms | 1,062 ms | — | — | 412.0 MiB |
| 1,000 / 8 | 200.8 ms | 29.5 ms | 1,475 ms | 542 ms | 5.0 ms | 509.7 MiB |

Every profile completed all 80 workflows and exact scoped totals. Maximum offered
lag was 3 ms. The eight-viewer case had a 1,164 ms maximum patch gap, 25.4 MiB largest
sampled LiveView, empty sampled mailboxes and no surviving viewer processes after
close. Its VM settled at 183.4 MiB; retained store tables occupied 16.22 MiB and
files 13.32 MiB. Memory is sampled, including separate startup/seed observations;
terminal runtime/history remains retained. Five filter interactions per browser
profile are a small sample. Full measurement definitions and phase data are linked
above; these figures are not production SLOs or unbounded-retention guarantees.

Evidence: `/tmp/loom-d4-load-qualified/report.json`, source SHA-256
`317652c279499b190d4de0481276711f91280c48891f7c956eebbb2be0ecbc56`, Intel Core Ultra 9
185H / 22 logical CPUs, Linux 7.1.9, Elixir 1.20.2 / OTP 29 and Chromium
151.0.7922.34. The host and browsers share one development machine; no test/build
qualification ran concurrently with this final matrix. Screenshots and raw
latency/storage/process samples are retained beside the report. Fixture logs also
contain the demo's existing missing favicon error-template messages; tested data
routes and LiveViews completed without browser exceptions.

The same candidate passed **all 26 combined release stages and 336 suite tests**,
plus two independent package-consumer tests:
`/tmp/loom-d4-release-qualified/report.json`. Native 186, SDK 27, Code 30, dashboard
29, remote host 11, dashboard host 52, separate retention 1. Recovery, full restore,
retry, scheduled retry, repair, authenticated remote recovery, both package checks,
Code release and desktop/mobile Chromium passed; browser duration was 37.02 s.
Architecture remains 55 engine/12 product modules, and fresh xref reports 133 unused
exports with no undefined calls. Formatting and whitespace checks passed.

**D4 is complete for the documented measured profile.** The
[D4 closure record](d4-qualification.md) preserves D3's recovery/lifecycle limits
and explicitly excludes distributed scale, slow host policies, large graphs,
nonzero budget contention and retention soaks. D5 bounded bulk operations are next.

Earlier `/tmp/loom-d4-load-smoke`, `-initial`, `-idle`, `-shared`, `-indexed` and
`-events` runs are diagnostics, including failures and interrupted superseded
candidates. `/tmp/loom-d4-load-bulk` passed the final eight-viewer profile before
the complete matrix above. The fixed gates were not relaxed. No commit, push or
public package publication is part of this qualification.

## 2026-09-19 — D4 host-scoped dashboard navigation

Implemented [host-scoped navigation](design/host-scoped-navigation.md) on top of
`a889f9a`. Optional host callbacks supply a bounded, currently authorized catalog
and resolve opaque workspace IDs to trusted instance/context pairs. Legacy
single-workspace hosts remain supported. Explicit invalid/revoked selectors deny
without default fallback; the dashboard never discovers instances or converts
browser selectors into native authority.

Run links, pagination, filters, graph/attempt selection, activity/log inspection and
return links preserve the workspace. Switching clears old data, confirmations and
subscriptions. The host's artifact endpoint resolves the selected workspace again
before native attempt/artifact permission checks. The demo offers two distinct
resources in the existing Mnesia instance and one separate ephemeral ETS instance;
its default submission/metrics endpoints still target Studio.

Six host navigation tests cover scope/instance isolation, filtered links,
pagination/range controls, stale confirmation/subscription cleanup, same-workspace
reset, malformed selectors, artifact substitution and membership revocation before
confirmation. Four dashboard contract tests cover legacy hosts, exact catalog
membership, invalid/duplicate/oversized catalogs and resolver failures. The browser
suite adds desktop/mobile switching, history, detail/artifact links, reconnect and
unknown-target recovery. Browser qualification exposed LiveView replaying the
selector form on reconnect; disabling auto-recovery for this navigation form fixes
that regression while preserving existing activity-form recovery.

The focused complete browser run passed against source fingerprint
`3bfdf3f39bb743434c3cc1900fc2fb1ea4c5837598c2c0187b4ef8599e37545f`:
`/tmp/loom-d4-navigation-browser-fixed/report.json`, Chromium 151.0.7922.34.
The combined candidate passed **all 26 stages and 332 suite tests**, plus the
independent package-consumer tests, release checks and desktop/mobile browser
suite: `/tmp/loom-d4-navigation-qualified/report.json`, with the same source
fingerprint. Native: 182; SDK: 27; Code: 30; Dashboard: 29; remote host: 11;
dashboard host: 52; separate retention profile: 1. Recovery, full restore, retry,
scheduled retry, repair, authenticated remote-host recovery, independent SDK and
dashboard consumers, and the Code release passed. Architecture remains 55 Erlang
engine modules and 12 Elixir product modules, using only the public SDK.

The earlier `/tmp/loom-d4-navigation-release` run caught the selector form-recovery
regression in the browser; `/tmp/loom-d4-navigation-final` was interrupted to fix it.
These superseded runs are not the qualification evidence for this candidate.

Preview: `http://localhost:4111/loom`, PID `3718403`, fresh data/logs under
`/tmp/loom-dashboard-navigation-ready-yc0js2nc/`. All three workspaces and the
selector's reconnect setting were checked over HTTP. Existing preview stores were
preserved. No provider calls, commits, pushes or public package publication.

D4 remains open for representative concurrent viewer/executor qualification,
including query/render latency and storage/memory growth at a documented workload.

## 2026-09-19 — D4 opt-in API telemetry

Implemented [API telemetry](design/api-telemetry.md) on top of `6ae9c49`.
Instances opt in with `telemetry: true`. Eighteen fixed native API rows count
validated OK/error/exception completions and monotonic latency histograms, using
one atomic ETS update per observation. Payloads, identities, reasons and arbitrary
operation names never become labels. Cells saturate at a safe-integer sentinel;
unavailable/overflow state never reports fabricated samples. Recording failure
preserves the original command/query result or exception.

`Loom.telemetry/2` requires separate current `observe_telemetry` permission for the
entire instance, across scopes. Dashboard inspection and the optional
`Loom.Telemetry.prometheus/2` formatter share this authority. The host example's
`/demo/metrics` route resolves its current session, rejects revoked/forged access,
accepts the text format and disables caching. No metrics dependency, network
exporter, callback process, background collector or durable write path was added.

The final candidate passed **all 26 qualification stages**, on Elixir 1.20.2 / OTP 29:

- Native **182**, SDK **27**, Loom Code **30**, dashboard **25**, remote host **11**,
  budget-enabled dashboard host **46**, separate retention **1** — **322 suite tests**,
  plus two independent SDK consumer fixture tests.
- Native tests exercise all 18 facades, strict query/configuration boundaries,
  separate/revoked instance authority, cross-scope semantics, exception preservation,
  unavailable state, saturation, supervisor reset, fixed cardinality and concurrent
  histogram consistency. SDK tests count real submission/replay while preserving
  durable idempotency and verify denied/disabled export has no samples.
- Full backup/restore and abrupt-reopen fixtures verify fresh zero telemetry alongside
  restored charges and receipts. Existing crash recovery, retry, scheduled retry,
  repair and authenticated remote scenarios passed; the store remains schema 4.
- Chromium **151.0.7922.34** passed in **35.22 s**. New checks exercise Prometheus
  scrape headers/body, 18 dashboard rows, keyboard expansion, disclosure persistence
  across updates and mobile scrolling. The mobile telemetry screenshot was inspected.
  Host tests cover refresh/reconnect and telemetry-only versus whole-view revocation.
- Independent SDK/dashboard package consumers, packaged assets and Code release passed.
  Architecture (**55 engine / 12 product modules**), formatting and whitespace passed;
  fresh xref reported **132 unused exports**, no undefined calls.

Evidence: `/tmp/loom-d4-telemetry-release/report.json` and sibling logs/screenshots.
One unchanged source SHA-256:
`7316915b3299fc11403e22967a6dc8c746a94c1250d00a6819aaf59592b6a964`.

The empty-store benchmark compares 1,000 serial list calls and 8,000 calls from
16 concurrent callers with telemetry enabled/disabled. Enabled runs recorded all
9,001 calls including warmup. Native telemetry retained exactly **18 rows / 15,200
bytes** before and after the concurrent calls; enabled query-response size was
**8,481 bytes**. ETS serial list median/p95 was **23/47 µs off**, **34/58 µs on**;
Mnesia was **41/63 µs off**, **33/46 µs on**. Warmup/scheduling noise prevents treating
the latter as a speedup. Enabled metric-read p95 was **35/28 µs**, server component
render **221/57 µs**, and authorized exposition **558/294 µs**, for ETS/Mnesia fixture
runs respectively. Full samples and limitations are in the contract and
`/tmp/loom-d4-telemetry-benchmark.json` / `.log`.

An independent `prometheus-client` **0.26.0** text parser validated the generated
three metric families, **289 unique samples**, 18 cumulative histograms and matching
final counts. The parser was installed only in `/tmp`; it is not a Loom dependency.
Evidence: `/tmp/loom-d4-telemetry.prom` and `/tmp/loom-d4-telemetry-parser.json`.

This is API telemetry, not durable completion accounting, OTLP tracing or provider
lifecycle collection. Invalid envelopes, in-flight calls, untrappable caller loss
and telemetry reads are excluded; all scopes and command replays are included.
D4 remains open for host-scoped navigation and representative viewer/executor scale
qualification. No paid LLM calls or existing preview stores were used in validation.

## 2026-09-19 — D4 creation-cohort usage aggregation

Implemented [usage aggregation](design/usage-observability.md) on top of `a7d5856`.
`include_usage: true` in native/SDK list and aggregate queries summarizes every
retained attempt of matching readable workflows, independently of pagination.
Effective verified charges include corrections, failed/cancelled work and
superseded retries. Reservations remain separate; incomplete accounting withholds
the total, and verified zero differs from missing usage. Counts expose coverage,
overruns and corrections without receipts, outputs or instance budget headroom.

The existing exact-scope/list/read boundary and transactional attempt index apply.
Accounting has its own observation timestamp and ownership recheck. Attempt-bound
or JSON-safe integer overflow returns a usage-only refusal without partial sums.
No store migration, new write path, accounting import or admission change is added;
schema 4 and the qualified D3 retention/recovery boundaries remain intact.

Runs adds a responsive **Usage** panel with verified charges, unresolved reserves,
total and coverage. It follows creation-range/search/status filters across pages,
refreshes on reconnect, and clears with revoked run access. These are current
charges for the selected creation cohort, not spending during that time interval.

The final frozen candidate passed **all 26 combined qualification stages**:

- Native **176**, SDK **25**, Loom Code **30**, dashboard **24**, remote host **11**,
  budget-enabled dashboard host **44**, separate retention **1** — **311 suite tests**,
  plus two independent SDK consumer tests.
- New ETS/Mnesia tests cover scoped/denied/filtered attempts, pagination independence,
  verified zero, missing accounting, late receipts, superseded charges, corrections,
  bounds/overflow, ownership races, coherent concurrent reads and rollback. The
  existing abrupt-VM accounting fixture now checks totals after restart; the full
  backup/restore fixture verifies restored usage through the public SDK.
- SDK tests settle and correct actual fixture attempts, including idempotent replay.
  Host tests verify 42 attempts across a 21-run paginated cohort, refresh/reconnect,
  coverage and revocation. Chromium **151.0.7922.34** passed in **30.89 s** with
  usage assertions, mobile overflow and the existing action/recovery/reconnect
  scenarios. Final desktop/mobile Usage screenshots were inspected.
- Independent SDK/dashboard consumer builds, packaged assets, Code production
  release, remote delivery and crash/restore/retry/scheduled-retry/repair checks passed.
  Architecture (**54 engine / 12 product modules**), formatting and whitespace passed.
  Fresh xref reported **131 unused exports**, no undefined calls.

Evidence: `/tmp/loom-d4-usage-final/report.json` and sibling logs/screenshots.
Final source SHA-256: `d1b022b87768d9f38796c356e4128c2cc14a686e9bca321e60550082e57ec8f1`.
The initial browser invocation lacked its default Playwright executable; qualification
uses the already installed Chromium binary through `CHROMIUM_PATH`. Final panel
spacing and packaged CSS are included in the frozen candidate above.

The synthetic 20-sample benchmark is recorded in
`/tmp/loom-d4-usage-benchmark.json` and `.log`. At 1,000 stored workflows / 3,000
attempts, Mnesia full-query p95 was **50.83 ms**; a final-50-position window was
**1.65 ms**. At 5,000 workflows / 15,000 attempts, the full query correctly refused
usage beyond 10,000 authorized attempts, while the narrow query measured **2.67 ms**.
This measures cached local records and a synthetic policy, not production concurrency,
network probes or a fleet SLA. The contract records every sample and memory scope.

D4 remains open for telemetry, host-scoped navigation and representative concurrent
viewer/executor qualification. No paid LLM calls or existing preview stores were used.

## 2026-09-19 — D4 host-reported executor inventory and health

Implemented [executor inventory](design/executor-inventory.md) on top of `dfd9652`.
`Loom.executors/2` and the native query read an optional host provider independently
of workflow filters/time ranges. Collection and per-executor permissions are separate
from workflow reads and local capacity visibility. Reports are bounded to 128 rows /
64 KiB before scope/authority filtering; malformed, duplicate or oversized reports
fail as a whole. Provider failures disclose no private error/configuration details.

Current health/capacity become unknown for stale, future or missing observations;
last reported health remains explicitly labelled. A stale collection cannot make
recent-looking rows current. Valid empty reports differ from unavailable/denied
inventory and do not prove an empty physical fleet. Callback workers have a 250 ms
deadline and bounded heap, with guardian cleanup on caller exit and late-reply
suppression. No health cache, background poller, scheduling command or storage
migration is introduced; the store remains schema 4.

The Runs page adds **Remote executors**, with report times, freshness, health and
optional activity/limit, a mobile-scrolling table, and distinct unavailable/empty/
not-configured/denied states. Inventory ignores workflow filters. Refresh/reconnect
reauthorize and clear revoked data. Protocol timestamps beyond the calendar library's
range render as raw epoch milliseconds instead of crashing the view. The dashboard
host's four labelled examples are deterministic observations, not real workers.

The remote-host example adds an authenticated read-only health request, bound to
receiver identity, nonce, request digest and exact instance/scope. Sender, receiver
and native inventory permissions remain independent. Its transport key stays in the
host sender rather than Loom instance configuration. Healthy means that this receiver
answered with Mnesia running; activity/capacity and individual job progress remain
unknown. Health requests do not dispatch pending outbox work or change effect receipts.

The final candidate passed **all 26 combined qualification stages** on Linux,
Elixir 1.20.2 / OTP 29:

- Native **173**, SDK **25**, Loom Code **30**, dashboard **23**, remote host **11**,
  budget-enabled dashboard host **44**, separate retention **1** — **307 suite
  tests**, plus two independent SDK consumer fixture tests.
- Native tests cover exact scope and row authority, global revocation during callback,
  no provider call on denied collection access, stale/missing/future clocks, known
  zero versus unknown capacity, 128/129 rows, duplicate/oversized/invalid reports,
  exceptions, deadline and caller-exit cleanup, and invalid query/configuration.
- Authenticated receiver tests reject wrong keys/pins and scope/instance, honor all
  authority boundaries, preserve pending outbox state and clear health after receiver
  loss. The seven-VM remote fixture now checks the pinned receiver's health on every
  sender boot, including after receiver restart. All other crash/restore/retry/
  scheduled-retry/repair scenarios passed, as did independent SDK/dashboard consumers
  and Loom Code production release packaging.
- Chromium **149.0.7827.55** passed in **30.98 s**, including scope inventory under
  workflow search, stale health/capacity, mobile overflow and the existing keyboard/
  action/recovery/reconnect suite. Desktop and mobile inventory screenshots were
  inspected. Host tests cover independent time/search filters, refresh/reconnect and
  inventory-only versus whole-view revocation.
- Architecture (**53 engine / 12 product modules**), format and whitespace passed.
  Fresh xref reported **131 unused-export warnings**, no undefined calls.

The initial combined run caught an existing multi-VM fixture race: recovery could
advance the workflow revision after a suspended snapshot was read. The fixture now
rereads only after a `stale_revision` refusal before its explicit continuation; other
errors still fail. Runtime revision checks and accepted-command replay remain intact.
Final evidence: `/tmp/loom-d4-executors-complete/report.json` and sibling logs/screenshots.
One unchanged non-Markdown source SHA-256:
`9cb39f73bc13758b15ffb764e2c6cac2bbae2b9724fa866bf76f2b958477af6a`.

The final cached-provider benchmark `/tmp/loom-d4-executors-benchmark.json` (and `.log`)
measured 20 warm reads/renders at 1/32/128 reported rows, including foreign/denied and
stale entries. At 128 reported / 103 visible rows, query median/p95 was **0.576/0.592 ms**,
render median/p95 **0.502/0.565 ms**, response **19,177 bytes**, HTML **45,869 bytes**.
The contract records all sample sizes. These single-viewer synthetic measurements
exclude network probes and real policy costs; they do not qualify production polling
fan-out, total VM memory or a fleet latency SLA.

D4 remains open for usage aggregation, telemetry, host-scoped navigation and
representative concurrent-viewer/executor qualification. No paid LLM providers or
existing preview databases were used. Health is host-reported evidence, not proof of
external-effect completion, cleanup, available slots or physical fleet completeness.

## 2026-09-18 — D4 finish-time buckets and schema 4

Implemented [finish-time observations](design/finish-time-observability.md) on top
of `a2ae149`. `Loom.history/3` and the native query select current terminal outcomes
by finish time, independently of creation cohorts, with authorized counts, normalized
finishes/hour, failed share and nearest-rank duration percentiles. Fixed empty and
partial buckets, unknown durations and unplaced terminal records are explicit.
These are current retained outcomes: retry/continuation can change earlier buckets.
The dashboard uses the bookmarked range for separate creation and finish views,
with a stacked chart, exact bucket table and disclosure state preserved on refresh.

A transactional scope/status/finish index bounds candidates before search/read
filtering. Missing finish times count toward the scan bound regardless of age;
results never return partial totals on overflow. Schema 4 adds `loom_finish_index`
and readiness to full backup inventory, with nonempty namespace backups and atomic
migration from schema 3. Older binaries reject the upgraded namespace. Admission,
commands, effect execution and accounting semantics are unchanged.

The final candidate passed **all 26 combined qualification stages** on Linux,
Elixir 1.20.2 / OTP 29:

- Native **167**, SDK **24**, Loom Code **30**, dashboard **22**, remote host **9**,
  budget-enabled dashboard host **43**, separate retention **1** — **296 suite
  tests**, plus two independent SDK consumer fixture tests.
- Native/store coverage includes both backends, old-created/new-finished runs,
  exact boundaries, empty/partial buckets, duration coverage and percentile rules,
  list/read denial, foreign scope, pre-policy bounds, coherent concurrent reads,
  key moves/deletion/rollback, real schema-3 backup restoration and missing readiness.
  Three abrupt VMs verify committed finish keys and reject interrupted changes.
  Import checks preserve unplaced legacy records and require schema-4 readiness.
- All multi-VM effect recovery, full restore, retry, scheduled retry, repair and
  authenticated remote delivery fixtures passed. Independent SDK/dashboard
  consumers and Loom Code production packaging passed.
- Chromium **149.0.7827.55** passed in **35.58 s**, including empty finish coverage,
  24 exact bucket rows, keyboard expansion preserved across live patches, mobile
  scrolling and the existing actions/recovery/reconnect suite. Desktop and expanded
  mobile bucket screenshots were inspected. Host integration verifies real terminal
  transitions, refresh/reconnect and complete clearing on authority revocation.
- Architecture (**52 engine / 12 product modules**), format and whitespace passed.
  Fresh xref reported **130 unused-export warnings**, no undefined calls.

The first combined run exposed an existing restart fixture race: suspended state
was visible before its coordinator bootstrap settled the final revision. The test
now waits for recovery and coordinator bootstrap before editing fixture limits and
issuing revision-bound commands. Runtime revision checks were not weakened.
The subsequent complete run passed against one unchanged non-Markdown source SHA-256:
`620efb7f6bd3c222c843a4ac2fe1f2741b8ca4dd80d7d2aae613fe4bb72d7de7`.
Evidence: `/tmp/loom-d4-history-final/report.json` and sibling logs/screenshots;
initial failure retained at `/tmp/loom-d4-history-release/report.json`.

The disposable benchmark `/tmp/loom-d4-history-benchmark.json` (and `.log`) covers
100/1,000/5,000 stored workflows, foreign/denied records and missing finish timestamps,
with every creation before the selected finish interval. At 5,000, ETS/Mnesia full
query median/p95 were **170.85/253.63 ms** and **262.63/493.35 ms**. Narrow queries
(50 known-time candidates plus unknown-time records) were **0.71/1.18 ms** and
**1.83/3.37 ms**. Rendering 24 buckets was **0.92/1.18 ms** and **1.18/3.76 ms**;
responses stayed about 7.8 KB. Backend table memory was 29.7/32.0 MB, including the
whole synthetic store. See the contract for all sample sizes and workload details.
These are single-reader measurements, not a multi-viewer polling or fleet SLA.

D4 remains open: remote executor inventory/health, usage aggregation, telemetry,
host-scoped navigation and representative concurrency/scale qualification remain.
No providers, paid LLM APIs, preview stores or live user servers were used.

## 2026-09-18 — D4 indexed durable reservation totals and schema 3

Implemented [durable reservation cohort totals](design/reservation-observability.md)
on top of `07342f3`. `include_execution` now projects all stored attempts of the
readable matching workflow cohort into held/released/denied counts, using the
existing native capacity rules. A bounded ownership index avoids scanning unrelated
attempt bodies. Pagination does not change totals. `attempt_scan_limit` caps readable
attempt history at 10,000; overflow gives the reservation subprojection an explicit
limit status without partial counts or loss of run/local-worker totals. Each data
source has its own timestamp. Shared outstanding-limit disclosure requires
`observe_capacity`; finite zero, unlimited and hidden are distinct. Scope totals do
not establish shared-instance headroom, and remote health remains unknown.

Schema 3 maintains `loom_execution_index` transactionally on insert, owner-key move
and deletion, without duplicating lifecycle state. Nonempty schema-2 namespaces
receive a full pre-upgrade backup and transactional backfill. Full backup inventory
now includes both indexes and readiness markers. Schema-1/2 import receipt replay
remains compatible; schema-3 replay requires execution readiness. Missing readiness
and future versions fail closed. Existing admission scans, reservation release,
usage accounting, commands and runtime scheduling are unchanged.

The combined final candidate passed **all 26 qualification stages** on Linux,
Elixir 1.20.2 / OTP 29:

- Native **162**, SDK **23**, Loom Code **30**, dashboard **21**, remote host **9**,
  budget-enabled dashboard host **42**, separate retention **1** — **288 suite
  tests**, plus two independent SDK consumer fixture tests.
- Native/store tests cover exact and overflowing limits; hidden, foreign and
  nonmatching history; legacy uncertainty; budget/capacity refusals; zero/hidden
  limits; rollback; ownership changes; and coherent counts during transactional
  concurrent settlement. Public SDK and host tests verify held remote work with
  zero local workers, then release after verified reconciliation.
- Actual schema-2 backup restoration rebuilds execution keys while retaining
  creation indexes, evidence and counters. The abrupt three-VM store fixture proves
  committed key durability and rejects uncommitted insertion/ownership changes.
  The commit/reopen/full-restore fixture now queries held reservations directly;
  import checks verify counts and fail on missing execution readiness.
- All multi-VM host recovery, full restore, retry, scheduled retry, repair and
  authenticated remote delivery fixtures passed. Independent SDK/dashboard
  path/pinned-source/source-removed consumers and Loom Code production release passed.
- Chromium **149.0.7827.55** passed desktop/mobile/keyboard/actions/recovery/activity/
  bookmarks in **32.36 s**, including cohort reservation counts, released history
  and the unlimited ceiling. The mobile reservation screenshot was inspected.
  Rebuilt CSS is included in the qualified candidate.
- Architecture (**50 engine / 12 product modules**), format and whitespace checks
  passed. Fresh xref reported **127 unused-export warnings**, no undefined calls.

Evidence: `/tmp/loom-d4-reservations-release/report.json` and sibling logs/screenshots.
One unchanged non-Markdown source SHA-256:
`db26595d0722c0b85af91355a4377061837b863c6cae30aed28e5b472bc2d832`.

The deterministic benchmark `/tmp/loom-d4-reservations-benchmark.json` (and `.log`)
uses 100/1,000/5,000 stored workflows, one operation per definition, three attempts
per workflow, foreign scopes and stable read denials. Twenty warm samples measured
Mnesia p95 **106.140 ms** for 1,000 workflows/2,385 readable attempts and **5.756 ms**
for the narrow query in a 5,000-workflow/15,000-attempt store. The large full cohort
correctly reports the attempt limit (11,916 readable attempts); its **410.110 ms**
p95 measures that limit path, not full totals. Narrow queries cover at most 135
same-scope attempts. Store-table memory was **35,864,144 bytes** for Mnesia at 5,000
runs/15,000 attempts; this is not peak VM/query memory. The
[measurement table](design/reservation-observability.md#qualification-and-measured-baseline)
records ETS results and limitations. Synthetic idle records and shared-machine
warm timings do not qualify active-worker, concurrent-viewer or production scale.

No LLM/provider calls were made, and running previews were not used or migrated.
**D4 remains open:** throughput/latency time buckets, usage aggregation, telemetry,
remote executor health/inventory, scoped navigation and representative load evidence.

## 2026-09-18 — D4 local execution cohorts and shared worker visibility

Implemented the [execution observation contract](design/execution-observability.md)
on top of `b5a3d93`. Optional `include_execution` on native/SDK list and aggregate
queries adds operation/version step states and local active/queued counts for all
readable matching workflows, independent of pagination. The dashboard uses this
projection in **Execution and local capacity**. A separate `observe_capacity`
permission discloses only the shared worker ceiling. Hidden runs can use that pool;
visible counts never claim headroom. Runtime observations have their own timestamp.
Timeouts become unknown, and optional size limits preserve run totals. Durable
reservation totals and remote health remain explicitly unknown in this view.

The final combined matrix passed **all 26 stages** on one unchanged non-Markdown
candidate (Linux, Elixir 1.20.2 / OTP 29):

- Native **157**, SDK **23**, Loom Code **30**, dashboard **19**, remote host **9**,
  budget-enabled dashboard host **42**, separate retention **1** — **281 suite
  tests**, plus the independent SDK consumer fixture tests.
- New native coverage exercises ETS/Mnesia scope and per-run denial, hidden shared
  occupancy, filter/page independence, revoked ceiling authority, unavailable
  service observations, real local queuing/completion and recovery with zero local
  leases but retained uncertain step state. Host callbacks remain outside storage
  transactions. Step/operation-version bounds and opt-in omission are checked.
- SDK/component/host tests cover public output, unknown values, separate projection
  limits, reconnect and clearing revoked configuration/read access.
- Full crash/restart, restore, retry, scheduled retry, repair and authenticated
  remote-host scenarios passed; independent path/pinned-source/source-removed
  SDK/dashboard consumers and Loom Code production release passed.
- Chromium **149.0.7827.55** passed the full desktop/mobile/keyboard/activity/action/
  recovery/bookmark checks in **32.07 s**. It also verifies execution operation rows,
  filtered gate counts and the shared-capacity explanation; mobile overflow checks
  include the new panel. Desktop/mobile screenshots were inspected. Rebuilt CSS
  is included in the qualified source fingerprint.
- Architecture, formatting and whitespace checks passed. Fresh xref reported only
  the repository's unused-export warnings, with no undefined calls.

Evidence: `/tmp/loom-d4-execution-release-final/report.json` and sibling logs/screenshots.
Source SHA-256: `c817a1e6755064c9d0addb928c2dda72eb51035b4055bd6f5b5b05f29f491051`.
An earlier combined run was deliberately interrupted before final qualification
when panel spacing and compiled assets were completed; its partial results are
not the final qualification claim.

The 20-sample warm synthetic benchmark is retained in
`/tmp/loom-d4-execution-cohort-final.json` and `.log`; the
[contract's measurement table](design/execution-observability.md#measured-baseline)
records all 100/1,000/5,000-row results and limits. Mnesia at 1,000 stored runs:
**52.816 ms p95** list with execution and **1.807 ms p95** narrow execution query.
At 5,000 stored runs the readable definitions exceed the 10,000-step projection
budget: run totals remain valid, but **535.917 ms p95** full-list timing measures
that optional limit path. The narrow projection remains available at **2.155 ms
p95**. Store-resident memory remains 29,787,224 bytes. Shared-machine activity,
synthetic idle definitions, unknown step metadata and lack of peak-memory or
active-worker/concurrent-viewer measurement prevent fleet-scale/SLA conclusions.

No schema, admission, persistence, accounting or cancellation semantics changed.
No provider calls were made; existing preview servers were not used. **D4 remains
open:** durable reservation totals/indexes, remote executor observations, time
buckets, usage, telemetry, navigation and representative contention/scale evidence
remain future slices.

## 2026-09-18 — D4 bounded creation index, newest-first cursors and schema 2

Committed/pushed the preceding cohort slice as `73a949c`, then implemented the
[indexed query checkpoint](design/workflow-aggregates.md). Project key changes,
deletes and rollback maintain a durable scoped creation index transactionally.
`scan_limit` caps scope/time candidates at 10,000 (caller may lower it); oversized
ranges return `query_limit_exceeded` without partial totals. Newest-first cursors
bind instance/scope/filters/range and use workflow ID to break creation-time ties.
Legacy ID ordering remains available. The dashboard keeps editable range controls
and first-page recovery links on cohort errors and does not show false zero totals.

Mnesia schema 2 atomically rebuilds the index from schema 1 after a full backup of
nonempty namespaces. Schema 0 first takes its existing normalization path. Schema-1
binaries refuse upgraded namespaces; missing schema-2 index tables/readiness markers
fail closed. The index joins the required full-backup inventory. Full restore,
original command/import receipts, counters and unknown accounting evidence retain
their existing boundaries. Partial/live restore and mixed-version writing remain
unsupported; hosts must quiesce writers for upgrade.

Final combined qualification on Linux, Elixir 1.20.2 / OTP 29 passed **all 26 stages**
with one unchanged non-Markdown candidate:

- Native **154**, SDK **23**, Loom Code **30**, dashboard **17**, remote host **9**,
  budget-enabled dashboard host **41**, retention scenario **1** — **275 suite
  tests**, plus the SDK consumer fixture tests in package qualification.
- New tests cover ordered equal-time pagination, insertion between pages, forged
  cursor/filter/scope bindings, exact limits, hidden/nonmatching candidates counting
  toward scan bounds, narrowing a range, index moves/deletes/rollback and imported
  aggregate visibility. The abrupt three-VM store fixture now also verifies index
  durability and rejection of uncommitted moves. Actual schema-1 backup restoration
  rebuilds the index, preserving records; missing schema-2 readiness is rejected.
- All six multi-VM host scenarios passed: effects/recovery, full restore, retry,
  scheduled retry, repair and remote delivery/fencing. SDK/dashboard package
  consumers, source-removed releases and the Loom Code production release passed.
- Chromium **149.0.7827.55** passed the complete desktop/mobile/keyboard, bookmark,
  recovery-control, activity and budget scenarios on an isolated ephemeral host.
- Architecture passed with **47 engine / 12 product modules**. Fresh xref had only
  unused-export warnings, no undefined calls. All checked formatting and whitespace
  gates passed.

The benchmark now spreads creation times and measures a narrow final 50-position
window plus bounded refusal. At 5,000 Mnesia rows, the narrow aggregate measured
**1.80 ms p95**, refusal with a 25-candidate cap **0.30 ms**, and full page/totals
**476.30 ms**. Resident store memory was 29.79 MB. Full-cohort cost remains higher
than the earlier 332.22 ms / 27.67 MB baseline; indexing benefits selective ranges
and gives explicit bounds, not an unconditional speedup. The contract records row
bounds versus clock/memory limits, index read-lock contention and workload caveats.
Separating key traversal from record reads removed an initial quadratic Mnesia
transaction-bookkeeping regression (about 1.09 s full-range p95).

The checks also exposed two fixture issues: the import replay test needed a
coordinator bootstrap barrier before comparing snapshots, and the remote-host test
reopened a leftover temporary directory because VM-local unique integers repeat
across VMs. The latter stopped the first combined run. Tests/benchmark now create
fresh directories exclusively; the final full matrix passed without skipping gates.
No production lifecycle semantics were weakened and no provider calls or preview
server changes were made.

Evidence: `/tmp/loom-d4-index-release-final/report.json`, per-stage logs and browser
screenshots; `/tmp/loom-d4-index-cohort-final.json` for measurements. Base `73a949c`;
candidate SHA-256 `59478d746215361fb1b7be2ce09076e09dbf327eb6eb60f36a4ee37a0e8731ca`.
D4 remains open for executor/capacity views, time-series outcomes/latency, usage
aggregation, telemetry and representative concurrent-viewer scale qualification.

## 2026-09-18 — D4 creation-cohort aggregates and dashboard ranges

Implemented [authorized creation-cohort totals](design/workflow-aggregates.md):
`Loom.aggregate/3`, optional paired creation bounds on `Loom.list/3`, and an
all-page aggregate returned with each page from the same metadata snapshot.
The dashboard replaces page-only cards with matching-run/status totals and terminal
duration coverage, adds fixed UTC range bookmarks and preserves the range through
pagination/refresh. Unknown duration evidence stays unknown. D4 remains in progress.

Validation on Linux, Elixir 1.20.2 / OTP 29:

- Native **151**, SDK **23**, dashboard package **16**, budget-enabled dashboard
  host **41** — **231 tests passed** (the separate retention scenario was excluded).
- Native ETS/Mnesia fixtures cover both range boundaries, more than one page,
  search/status filters, tenant isolation, per-ID read denial, revocation, empty
  results, missing duration evidence and invalid contracts. A concurrent writer
  proves page/totals retain one captured view and read callbacks hold no store lock.
- LiveView checks 21 matching runs across two pages, bookmark/reconnect/polling,
  minute-precision dates, empty ranges, malformed/reversed input and clearing totals
  after read revocation. Existing detail URLs remain unchanged.
- Chromium **149.0.7827.55** passed the complete dashboard browser scenarios,
  including UTC bookmarks, mobile aggregate/range layout and existing recovery,
  action, activity, keyboard and budget interactions. The new mobile list check
  exposed an offscreen accessible table label escaping its scroll container;
  positioning that container fixes the overflow without hiding the table.
- The reusable `scripts/check_dashboard_cohort.exs` fixture measured query/render
  latency and resident table/directory growth at 100, 1,000 and 5,000 stored runs,
  with cross-tenant and per-workflow denied records. At 5,000 rows, Mnesia page plus
  totals measured **332.22 ms p95**, versus **1.12 ms p95** for rendering 20 rows.
  This is a full metadata scan baseline, not a fleet-scale or end-to-end SLA claim.
- Architecture, asset build, Mix formatting and whitespace checks passed. No
  provider calls or preview server changes were involved.

Evidence: `/tmp/loom-d4-{native,sdk,dashboard,host}.log`,
`/tmp/loom-d4-cohort.json`, and `/tmp/loom-d4-browser-zaa2f44h/` (browser report,
log and desktop/mobile screenshots). The first browser attempts exposed the mobile
layout failure; the final full run passed after the fix. D3's broader release
matrix was not rerun for this slice. Next: bounded/indexed querying and stable time
ordering, followed by executor/capacity views, time-series metrics and usage totals.

## 2026-09-18 — D3 supported-profile closure and combined release qualification

Closed D3 for the [documented fixed-DAG, single-node Mnesia recovery profile](d3-qualification.md).
The user-approved scope explicitly defers production transport/distributed ownership,
live rollback, full archival/receipt expiry and historical accounting backfill.
D4 fleet and historical observability is next; this is not a public package release
or a claim of exactly-once arbitrary external effects.

Added a real restart compatibility matrix for removed/versioned operations, changed
adapter modules/effect/dispatch/reservation bindings, budget enablement and policy
modules. Each incompatible deployment leaves original records and attempts unchanged.
Returning to compatible handlers still requires current authority and explicit resume.
Future adapter/envelope versions refuse inspection. The event-history crash fixture
now also restores a quiescent full backup into a fresh directory, preserving archived
correction audit, original/effective usage, exact cursor floors, replay and unknown holds.

`scripts/check_d3_release.py` passed **all 26 stages** with one unchanged source
fingerprint on Linux, Elixir 1.20.2 / OTP 29:

- Native **148**, SDK **22**, Loom Code **30**, dashboard package **16**, remote host
  **9**, budget-enabled dashboard host **39**, retention scenario **1** — **265 suite
  tests passed**, plus two isolated SDK consumer fixture tests.
- Six host multi-VM scenarios passed: effect/budget/continuation recovery, full
  backup/restore, explicit retry, delayed retry, bounded repairs and authenticated
  remote adapters. These scenarios use 25 VM boots in total and disposable data.
- Path and pinned-Git SDK consumers compiled with the C compiler disabled; a Mnesia
  release booted twice after source removal. The pinned-Git dashboard consumer built
  and served its release with asset sources removed. Generic releases excluded Loom
  Code; the separate Loom Code production release also built successfully.
- Chromium **149.0.7827.55** passed desktop/mobile/keyboard, reconnect, activity,
  approval/rejection/cancellation, outcome inspection, continuation/retry/scheduling,
  repair and budget scenarios on a fresh server using an ephemeral port.
- Fresh-source xref reported **122 unused exports**, no undefined calls. Architecture
  checks passed with **46 engine / 12 product modules**. All checked Mix formatting
  and whitespace checks passed; the audit corrected one pre-existing host policy
  formatting issue.

An initial browser attempt could not launch the missing Playwright headless-shell
build; final qualification explicitly selected the installed Chrome binary. Failed
attempts were retained separately. No browser gate was skipped, no provider calls
were made, and preview servers 4105/4106 were not contacted or restarted.

Final evidence: `/tmp/loom-d3-release-lhn_rkxm/report.json`, per-stage logs and
`dashboard-*.png` screenshots. Base revision `d7ed1b1`; verified non-Markdown candidate
SHA-256 `49bc1969914c4687dda12d497fb0a8a90d469d4a09d9909b5c38ab5c15349045`.
The runner checks the fingerprint again after all stages and retains full command
outcomes. The closure document records host versioning, clock, receipt-retention and
restore obligations as well as explicit deferrals.

## 2026-09-18 — D3 event retention and cursor expiry

Added opt-in `event_history_limit`, pinned to each new workflow, and transactional
pruning of its versioned event stream. The durable cursor floor advances with the
transition and rolls back with it. Pruned command audit details move into retained
idempotency receipts; tasks, effect evidence, accounting and unknown reservations
remain intact. Queries expose window metadata and explicit expiry/ahead errors.
SDK subscriptions report expiry and stop; dashboard history catches up with a notice
and keeps the run/action view usable.

Validation on Elixir 1.20.2 / OTP 29, Linux:

- Native EUnit **147 passed**, SDK **22 passed**, dashboard package **16 passed**,
  dashboard host with budget enabled **39 passed**, dedicated retention host scenario
  **1 passed** — **225 tests** across these suites/scenarios.
- Six new native tests cover ETS/Mnesia window bounds, ordered pagination, expired
  and ahead cursors, default/invalid configuration, scope/revocation, transactional
  rollback, pruning racing an authorized reader, retained gate audit and replay.
- Three fresh Erlang VM boots preserve the exact floor and pinned limit despite a
  changed startup limit, archived correction audit, original/effective usage,
  idempotent replies and an unrelated unknown reservation through abrupt exits.
  New admission stays blocked and reopening invokes no operation.
- SDK qualification holds an unacknowledged page while pruning advances, then
  verifies explicit expiry/normal termination, receipt replay and fresh-snapshot
  reconnect. LiveView qualification checks notices, stale history URLs, subscription
  recovery, approval and reload. Default host behavior and budget controls also pass.
- The full run exposed a pre-existing restart-test race: `repair_restart_test_`
  could read the suspended revision before coordinator bootstrap updated metadata.
  It now waits for recovery and a coordinator mailbox barrier before building its
  command. Production stale-revision checks remain unchanged.
- Architecture checks passed: **46 Erlang engine / 12 Elixir product modules**.
  Formatting and `git diff --check` passed. No paid provider calls, live preview
  restarts or production data changes were made.

Evidence: `/tmp/loom-d3-history-{eunit,sdk,dashboard,host,ui-retention}.log`.
The [event-history contract](design/event-history.md) bounds this checkpoint:
per-workflow versioned events only; diagnostic rows, receipts/audit, completed runs
and payloads retain separate lifetimes. Numeric cursors require host reset after
rollback restore. D3 remains open for release qualification, recovery/version
compatibility review and the remaining lifecycle/production boundaries.

## 2026-09-18 — D3 authorized accounting corrections

Added native `correct_usage` and public `Loom.correct_usage/3` with a validated
workflow builder. Separately authorized absolute usage adjustments preserve the
original settlement/receipt, append bounded private history and an atomic audit
event/command receipt, and apply to future instance/workflow budget admission.
Unknown costs retain reservations. Later reconciliation now preserves the first
verified settlement; changing accounting requires an explicit correction.

Validation on Elixir 1.20.2 / OTP 29, Linux:

- Native EUnit **141 passed**, SDK **21 passed**, Loom Code **30 passed**, remote host
  **9 passed** — **201 tests** across these suites.
- Eight new native tests cover downward/upward corrections, unchanged original
  records and output, admission/overruns, exact host receipt binding, wrong scope
  and attempt, revoked authority on replay, conflicting commands/receipts, stale
  amounts, competing corrections on ETS/Mnesia, integer/reason/history bounds,
  unknown reservations and preservation through subsequent outcome inspection.
- A waiting approval gate retains its candidate and evidence; a fresh revision
  can approve after correction. No accounting action dispatches or resumes work.
- Three disposable Erlang VM boots verify original and corrected usage, private
  receipts, exact command replay, one audit event and a separate unknown reservation
  through abrupt exits. Reopening does not replenish budget or invoke an adapter.
- SDK tests exercise the validated builder, reject unknown usage, apply/replay a
  correction, check private receipt exclusion, and recheck revoked authority.
- Architecture checks passed: **45 Erlang engine / 12 Elixir product modules**.
  Mix formatting and `git diff --check` passed. No paid provider calls or preview
  server changes were made.

Evidence: `/tmp/loom-d3-accounting-{focused,eunit,sdk,code,remote}.log`.
The [accounting contract](design/operation-budgets.md#authorized-accounting-corrections)
documents the 32-correction attempt bound, host receipt verification and immutable
settlements. This adds no dashboard correction action, provider refund operation,
legacy accounting backfill or budget reset. D3 remains open; history retention/cursor
expiry and release qualification are next.

## 2026-09-18 — D3 authenticated remote host adapters

Added `examples/remote_host`, connecting the durable sender outbox to public SDK
submit/inspect/cancel adapters and a pinned Mnesia receiver incarnation. A supervised
host dispatcher uses bounded authenticated loopback messages. Queue admission stays
uncertain; inspection never dispatches; cancellation persists fence intent. Native
result policy checks fresh receiver evidence, current authority and verified usage.

The integration exposed a continuation defect: explicit resume after reconciliation
of the final step stayed `running`, because completed tasks produced no new status
notification. Coordinator bootstrap now synchronizes persisted task status before
evaluating readiness. A dedicated ETS/Mnesia regression preserves completed step
evidence and one attempt; inspection alone still leaves the workflow suspended.

Validation on Elixir 1.20.2 / OTP 29, Linux:

- Native EUnit **133 passed**, SDK **21 passed**, Loom Code **30 passed**, remote host
  **9 passed** — **193 tests** across these suites.
- Host tests cover read-only native inspection before delivery, verified capacity
  and zero-usage settlement, explicit final-step continuation, cancellation before
  acceptance and after completion, sender/receiver/native authority revocation,
  forged receipts, wrong scope/key/receiver pin, rejected replacement configuration,
  modified/compressed/oversized frames and a signed response with the wrong nonce.
- `scripts/check_remote_host.py` passed with **five sender VM boots and two receiver
  VM boots** using separate disposable databases. It drops a reply after receiver
  commit, persists cancellation through the SDK, abruptly stops/reopens the receiver
  with its original identity, and recovers through the actual supervised dispatcher.
  The receiver records one mutation; sender delivery count remains two and the
  cancelled entry retains zero deliveries/one fence. SDK command replay, private
  reference recovery, capacity/usage durability and explicit resume are verified.
- The new host compiled with warnings as errors. Architecture checks passed:
  **44 Erlang engine / 12 Elixir product modules**. The example consumes public SDK
  APIs; its Mnesia tables and transport remain host-owned.
- No provider/API calls, production data changes or preview-server changes were
  made. This checkpoint changes no dashboard UI.

Evidence: `/tmp/loom-d3-remote-host-{eunit,sdk,code,tests,recovery}.log`.
The [example contract](../../examples/remote_host/README.md) bounds the qualified
profile: shared-key authenticated loopback, no encryption, single-node Mnesia per
peer and a fixture authority backend. General Internet transport, identity/key
lifecycle, stale-storage recovery and arbitrary executor cleanup remain outside it.
D3 remains open; authorized accounting corrections are next, followed by history
lifecycle and remaining release qualification.

## 2026-09-18 — D3 bounded durable sender outbox

Added opt-in `loom_outbox_mnesia` and public `Loom.Outbox`: original envelope and
destination binding, durable delivery/fence intent, bounded dispatch claims, backoff,
current authorization before transport and after verification, and receiver evidence
settlement. Cancellation invalidates an outstanding acknowledgement while preserving
the receiver's actual terminal outcome. The helper does not start a dispatcher or
change workflow state; transport and supervision remain host-owned.

Validation on Elixir 1.20.2 / OTP 29, Linux:

- Native EUnit **132 passed**, SDK **21 passed** — **153 tests** across these suites.
- Nine new local sender tests cover immutable bindings/scoped reads, capacity races,
  future/corrupt schemas, envelope bounds, nested calls, lost replies, current and
  revoked authority, cleanup authority, forged/misbound evidence, callback timeout,
  dispatcher death, claim expiry, deadlines, backoff, running inspection and both
  cancellation/completion race orders. Attempts remain bounded; cancellation has
  its own allowance and does not invent a cancelled receiver result.
- The remote sender test uses **four sender VM boots and one receiver VM** with
  separate temporary databases and ephemeral loopback TCP. Queue/fence intent
  survives abrupt exit. The sender then dies after receiver commit but before saving
  evidence; recovery produces one receiver mutation, retains consumed attempts and
  delivers the persisted fence. Another reopen verifies final receipts/counts and
  unchanged capacity. The SDK test exercises the facade through Mnesia reopen.
- Fresh isolated SDK path/pinned-Git consumers and two Mnesia release boots passed.
  The disposable packaging snapshot was
  `80268e6c7736ef911c57fc09fa006d4ba3cfd2a0` (not a user-repository commit).
- Architecture checks passed: **44 Erlang engine / 12 Elixir product modules**.
  Fresh-source xref reported **122 unused exports**, no undefined calls, and the
  expected exit status 1 for unused exports.
- No provider/API calls, production database changes or preview-server changes
  were made. There are no dashboard changes in this checkpoint.

Evidence: `/tmp/loom-d3-outbox-{focused,eunit,sdk,package,xref}.log`.
See the [sender contract](design/durable-outbox.md) for exact bounds and host duties.
The transport fixture remains test-only. Authenticated end-to-end host adapter
integration and accounting/history lifecycle qualification remain open in D3.

## 2026-09-18 — D3 remote receiver delivery and pre-acceptance fencing

Added native `loom_effects_mnesia:fence/2` and public `Loom.Effects.fence/2`.
An authorized host can persist a cancelled tombstone before an operation arrives,
blocking delayed acceptance/completion at its transactional Mnesia boundary. Fences
share completion's lock, preserve completed receipts, remain possible after deadline
and consume bounded ledger capacity. Existing `cancel/2` behavior is unchanged.

Validation on Elixir 1.20.2 / OTP 29, Linux:

- Native EUnit **122 passed**, SDK **20 passed** — **142 tests** total.
- The remote conformance fixture uses actual ephemeral loopback TCP connections,
  two receiver VM boots, an abruptly halted sender VM and isolated Mnesia storage.
  It covers lost requests, completion/fence acknowledgements, twenty delivery/fence
  races, four concurrent duplicate deliveries, late worker completion, a receiver
  worker surviving sender death and receipt/fence durability after receiver death.
- A running admission survives receiver restart without inventing completed work
  or restarting a worker. Explicit fencing then blocks late completion. Changed
  generation/attempt bindings reject after restart; terminal receipt replay retains
  exactly zero or one host mutation according to the committed outcome.
- Local tests cover fencing before acceptance, after deadline, at capacity, inside
  a nested transaction and after already completed work. The SDK reopens a cancelled
  tombstone and verifies delayed acceptance/completion cannot execute a mutation.
- Mix formatting, `git diff --check` and the architecture boundary check passed
  (**43 Erlang engine / 12 Elixir product modules**).
- The first sandboxed remote test failed at loopback bind with `eperm`. The focused
  suite passed with local socket permission; the final full native suite used that
  permission and passed. No provider/API calls or preview-server changes were made.

Evidence: `/tmp/loom-d3-delivery-{focused,eunit,sdk}.log`.
See the [receiver contract](design/remote-effect-boundary.md) for the qualified
failure matrix and host obligations. The fixture transport is test-only; production
authentication, durable sender dispatch and external effects beyond Mnesia remain
unqualified. D3 remains in progress, with bounded host-owned sender outbox dispatch
next, followed by remaining remote integration and accounting/history lifecycle work.

## 2026-09-18 — D3 offline generic standalone import

Added trusted host administration through `Loom.Import.preview/2` and `apply/3`.
Supported standalone tables copy into an empty scoped instance while preserving
original instance/scope, workflow and attempt identities, command receipts, evidence,
budgets, legacy costs, activity and counter high-water marks. Apply requires a full
backup and commits copied records/counters with an idempotent import receipt. It
does not dispatch operations or overwrite later destination progress on replay.

Validation on Elixir 1.20.2 / OTP 29, Linux:

- Native EUnit **120 passed**, including ten import tests; the focused **10 passed**
  again after final receipt validation and fixture assertions. SDK **20 passed** and
  Loom Code **30 passed**, for **170 tests** across these suites.
- Import tests cover current/pre-extraction generic layouts, unchanged source and
  unrelated instances, preserved budgets/costs/activity, current authority, original
  deadlines, command replay, unsupported coding data, orphan records, missing tables,
  pending schedules, row bounds, invalid layouts, future schemas, nonempty targets,
  stale preview/source, backup failure and source recheck under the commit lock.
- Concurrent imports return one durable receipt. Failure after a staged project
  write rolls back all imported rows and the receipt/counter. Empty fixed table
  infrastructure and unused backups may remain after failure.
- Four disposable VMs qualify acknowledged import across abrupt exit, fresh reopen
  and conservative recovery, actual pre-import backup restoration followed by import,
  and post-import backup restoration with the original receipt replay. Host evidence
  survives; a fixture marker confirms that recovery invokes no operation.
- The SDK test imports a real completed draft/review/approval workflow produced through
  public APIs. Its full snapshot and accepted gate receipt survive; replay invokes no
  operation, conflicting reuse rejects and revoked authority denies the old receipt.
- Fresh isolated SDK path/pinned-Git consumers and two Mnesia release boots passed
  with the final implementation. The disposable snapshot was
  `a7e35e7d4bc2a2f9f9c1df1437188f05c81607c5` (not a user-repository commit).
- Mix formatting, local documentation links, `git diff --check` and architecture
  checks passed. Architecture is **43 Erlang engine / 12 Elixir product modules**.
  Fresh-source xref reported the expected **115 unused exports** and no undefined
  calls. Its exit status is 1 for those documented unused exports.
- No provider/API calls, production database operations or dashboard changes were
  made. Existing preview servers were not modified. Browser checks were not needed
  for this offline administration API.

Evidence: `/tmp/loom-d3-import-{compile,eunit,targeted,sdk,code,package,xref}.log`.
See [standalone import](design/standalone-import.md) for the exact source layouts,
10,000-row / 64-MiB bounds and offline host responsibilities. Original coding-product
records without generic workflow metadata and identity rebinding remain unsupported.
D3 remains open for production remote delivery/fencing and accounting/history
lifecycle qualification; the next checkpoint is the remote delivery boundary.

## 2026-09-18 — D3 bounded repairs and host progress

Added optional fixed-DAG repair policies and typed host progress evidence. The native
progress guard verifies current host authority against the exact completed source
result/receipt, records cumulative repair admissions and stops repeated candidates,
cycles, unchanged progress or exhausted limits. Satisfied evidence carries the source
output forward without an executor call/reservation. A technical retry consumes a new
repair admission while retaining its original observation. Existing reconciliation,
approval, deadline, attempt and cost requirements remain binding.

Validation on Elixir 1.20.2 / OTP 29, Linux:

- Native EUnit **110 passed**, SDK **19**, Loom Code **30**, dashboard **16** and
  budget-enabled host **39** — **214 tests** total.
- Native ETS/Mnesia tests cover repeated/cycling candidates, unchanged and improving
  progress, repair bounds, satisfied passthrough, missing/forged evidence, invalid or
  inconsistent policy graphs, separate authority, invocation revocation, evidence
  and deadline changes during authorization, budget denial, technical retry counts
  and Mnesia reopen without replenished history. A denied budget admission remains
  counted; an earlier guard denial creates no attempted external operation.
- Loom Code v2 canonical workflows use signed review evidence and native repair
  groups. Tests show a repeated tree stops another coding call, satisfied rounds
  avoid invocation, and direct SDK submission cannot strip repair guards. Existing
  publication/gate, process cleanup, exception and provider-parser tests pass.
- Three disposable host VMs passed two abrupt exits: one admitted repair and its
  verified usage survive, the interrupted assessment is explicitly inspected, and
  continuation rejects the repeated candidate without a second repair. Original
  deadlines and command receipts remain; replay starts no work.
- The five-VM backup/restore and three-VM delayed-retry regressions passed. No generic
  repair module is involved in arbitrary remote effect fencing or automatic planning.
- Chromium **151.0.7922.34** passed the full budget-enabled dashboard flow plus repair
  reasons/counts, satisfied steps without attempts, keyboard source links, mobile
  fingerprints, disclosure state during refresh and reload. The blocked-repair mobile
  screenshot was visually inspected. The disposable port-4107 server was stopped;
  existing preview servers were preserved.
- Fresh isolated SDK path/pinned-Git consumers and two Mnesia release boots passed;
  the isolated dashboard release served packaged assets with source assets removed.
  The architecture check caught a name collision with retired coding repair modules;
  the generic module is `loom_progress_guard`, and fresh package/native checks passed
  after renaming it. No architecture allowlist was weakened.
- Mix formatting, Python compilation, browser-script syntax and `git diff --check`
  passed. Architecture is **41 Erlang engine / 12 Elixir product modules**, public SDK
  only. Xref in a fresh source copy reports the expected **115 unused exports** and
  no undefined calls, avoiding old local compiled modules.
- No provider or LLM API calls were made. All coding scenarios use deterministic
  local fixtures.

Evidence: `/tmp/loom-d3-repair-{eunit,targeted,sdk,code,dashboard,host,xref,architecture}.log`,
`/tmp/loom-d3-repair-{sdk,dashboard}-package.log`, `-recovery.log`, `-restore.log`,
`-scheduled-recovery.log`, `-browser.log`, `-repair-blocked-mobile.png` and
`-repair-satisfied-mobile.png`.
See [repair progress](design/repair-progress.md) for the host evidence contract and
its conservative progress metric. Loom Code v1 runs remain readable and require their
original compatible registrations for recovery; this does not migrate them to v2.
D3 remains open for standalone import, production remote delivery/fencing and
accounting/history lifecycle qualification. Dynamic repair planning is not implemented.

## 2026-09-18 — D3 delayed verified retry

Added `schedule_retry` and `cancel_retry` through the native API, SDK and dashboard.
A host explicitly schedules one exact verified retry-safe attempt at a future Unix
millisecond time; it stays suspended until due. Current schedule/retry authority,
evidence, contract and original limits are rechecked through invocation. Cancellation
binds the exact pending schedule. New attempts need separate reservations; old costs
and deadlines remain. Pending schedules survive restart, while consumed/interrupted
activation requires fresh recovery and receipt replay starts nothing.

Validation on Elixir 1.20.2 / OTP 29, Linux:

- Native EUnit **101 passed**, SDK **19**, Loom Code **29**, dashboard **16** and
  budget-enabled host **38** — **203 tests** total.
- Native schedule tests cover ETS/Mnesia, concurrent receipt replay and conflicts,
  unverified target rejection, invalid/final-deadline times, pending-schedule exclusion,
  early-dispatch prevention, exact cancellation/current authority/stale revision,
  due-time and invocation revocation, changed evidence, deadline expiry, 32 lifetime
  schedule requests, retained unknown budget reservation/new admission denial, Mnesia
  reopen and a crash after consumption before activation. The poll tolerates legacy
  records without native workflow metadata.
- Three separate host VMs passed two abrupt exits. A pending schedule and its exact
  due time survive; the new attempt executes once, retains separate verified charges
  and the original deadline/fence, and its consumed receipt does not reactivate work
  after the second exit. The formatted qualification script passed again.
- The existing five-VM full backup/restore regression passed. Restore documentation
  now explains closing schedule authority while validating the recovery point;
  restoration past newer effects remains outside the qualified boundary.
- Chromium **151.0.7922.34** passed the complete budget-enabled dashboard scenario,
  plus schedule confirmation, exact cancellation, keyboard focus, mobile overflow
  and reload. The mobile schedule screenshot was visually inspected. Final wording
  points to recovery evidence instead of claiming no automatic retry on scheduled runs.
- Isolated SDK path/pinned-Git consumers and two Mnesia release boots passed; an
  isolated dashboard release served packaged assets with source assets removed.
- Mix formatting, Python compilation, browser-script syntax, architecture and
  `git diff --check` passed. Architecture is **40 Erlang engine / 12 Elixir product
  modules**, public SDK only. Xref reports **115 unused exports**, including public
  commands, and no undefined calls.
- No provider or LLM API calls. The disposable port-4107 browser server was stopped;
  existing previews were preserved.

Evidence: `/tmp/loom-d3-schedule-{eunit,sdk,code,dashboard,host,xref,architecture}.log`,
`/tmp/loom-d3-schedule-{sdk,dashboard}-package.log`, `-recovery.log`, `-restore.log`,
`-browser.log`, `-schedule-confirmation-mobile.png` and `-scheduled-mobile.png`.
See [delayed retry](design/delayed-retry.md) for clock, polling, authority and recovery
bounds. Discovery scans one instance's projects and activates at most 16 due requests
per batch; large-workload scheduling latency is not qualified. D3 remains open for
repair/no-progress policies, standalone import and production remote delivery/fencing.

## 2026-09-18 — D3 explicit verified retry

Added the exact-attempt `retry` command, SDK builder/facade and **Retry operation**
dashboard confirmation. A successful host inspection must report `safely_retryable`
with a correlated receipt, and current host retry authority is checked through actual
invocation. Unknown, failed or cancelled status alone grants no retry. The old attempt
is retained as superseded; the new attempt has a new ID/generation, private retry
proof and its own reservation. Original deadlines, cumulative attempts, completed
work and prior charges/unknown usage remain binding. There is no automatic schedule.

Validation on Elixir 1.20.2 / OTP 29, Linux:

- Native EUnit **91 passed**, SDK **19**, Loom Code **29**, dashboard **15** and
  budget-enabled host **37** — **191 tests** total.
- Native retry tests cover ETS/Mnesia, concurrent command replay, stale/conflicting
  commands, invalid targets/input, unverified outcome rejection, revoked authority,
  per-step/total admission limits, new reservations with retained unknown charges,
  late usage settlement of superseded work, and interruption after durable acceptance
  but before activation followed by Mnesia reopen. Resume cannot bypass pending retry
  authority; the worker rechecks retry authorization before adapter invocation.
- Three separate host VMs passed two abrupt exits with a real local Mnesia fence:
  retry-safe evidence survives, the original mutation cannot commit late, separate
  attempts each retain verified charges, receipt replay starts nothing, and fresh
  continuation preserves completed work. The final formatted fixture passed again
  after clarifying cancellation versus retry-safe observation in the host policy.
- The five-VM full backup/restore regression passed, including exact records/counters,
  scope isolation, private host evidence, budgets, current authority and incomplete/
  corrupt backup rejection under the qualified quiescent profile.
- Chromium **151.0.7922.34** passed the full dashboard/budget scenario plus exact retry
  confirmation, keyboard focus, mobile overflow checks, both retained attempts and
  reload. The mobile retry confirmation screenshot was visually inspected.
- Isolated SDK path/pinned-Git consumers and two Mnesia release boots passed. The
  isolated dashboard release served packaged assets with source assets removed.
- Mix formatting, Python compilation, browser script syntax, architecture and
  `git diff --check` passed. Architecture remains **39 Erlang engine / 12 Elixir
  product modules**, public SDK only. Xref reports **113 unused exports**, including
  the new public command, with no undefined calls.
- No paid provider or LLM API calls were made. The disposable port-4107 server was
  stopped; existing preview servers were preserved.

Evidence: `/tmp/loom-d3-retry-{eunit,sdk,code,dashboard,host,xref,architecture}.log`,
`/tmp/loom-d3-retry-{sdk,dashboard}-package.log`, `-recovery.log`, `-restore.log`,
`-browser.log`, `-retry-confirmation-mobile.png` and `-retried-mobile.png`.
See [explicit retry](design/explicit-retry.md) for its one-target scope, host fence
obligations, interruption behavior and remaining D3 delayed retry/repair work.

## 2026-09-18 — D3 quiescent backup and restore qualification

Added a reproducible full Mnesia backup/restore fixture and a host recovery runbook.
The qualified profile is one local node, unchanged node identity, quiesced engine
and host writers, and a fresh restore directory. It covers scoped records plus host
mutations, receipts, cancellation fences and remote acknowledgements. It does not
qualify partial restore, standalone import or rollback past newer external effects.
Runtime engine and dashboard behavior are unchanged by this checkpoint.

Validation on Elixir 1.20.2 / OTP 29, Linux:

- Native EUnit **84 passed**. New tests restore actual version-zero/future-version
  backup artifacts, check migration with a new backup, preserve command data/scope/
  counter high-water marks, isolate another instance and reject unsupported versions.
- `python3 scripts/check_host_restore.py` **passed across five VMs**. Before starting
  the restored host, the fresh database matches every backed-up row and relevant
  table property. Public SDK checks then preserve two isolated instances, completed
  output/approval, command receipts/current authority, original deadlines, attempt
  counts, unresolved reservations, verified charges and a host cancellation fence.
- A fresh explicit continuation and remote inspection succeed without repeating
  operations. Reopening the restored database after an abrupt VM exit keeps unfinished
  work suspended and rejects automatic replay through an old continuation receipt.
- Corrupt backup installation rejects; a deliberately missing host receipt table is
  detected by fixture inventory preflight before application startup. This preflight
  is a host administrative responsibility, not a new automatic runtime restore guard.
- The final formatted five-VM fixture passed again. Python compilation, Mix script
  formatting, architecture and `git diff --check` passed. Architecture remains
  **39 Erlang engine / 12 Elixir product modules**, public SDK only.
- No LLM/provider calls or HTTP servers were used. Temporary restore databases were
  removed by the launcher; existing dashboard previews were not touched.

Evidence: `/tmp/loom-d3-restore-eunit.log`, `/tmp/loom-d3-restore-host.log`.
The [backup and restore runbook](design/backup-restore.md) defines the recovery-point
boundary and remaining host responsibilities. D3 remains in progress for standalone
import, production external delivery/fencing and dispatched-work retry/repair.

## 2026-09-18 — D3 explicit continuation after verified success

Added `Loom.resume/3`, a revision-bound SDK builder, native host authorization and
**Resume workflow** dashboard confirmation. Completed work stays intact; only
never-dispatched unfinished steps may proceed. Persisted total/per-step admission
limits, generations, original deadlines, budgets and operation/policy registrations
remain binding. Unresolved/failed/cancelled dispatched work and rejected gates cannot
be bypassed. This does not complete D3 retry/repair or production delivery work.

Validation on Elixir 1.20.2 / OTP 29, Linux:

- Native EUnit **83 passed**, SDK **19**, Loom Code **29**, dashboard **14** and
  budget-enabled host **35** — **180 tests** total.
- Native tests cover ETS/Mnesia continuation, unchanged recovered output, unresolved
  outcomes, authority, stale/conflicting/replayed and concurrent commands, contract,
  deadline/count/attempt limits, rejected gates, interrupted queued admissions at
  generation two, and interruption after request commit before activation.
- Four separate host VMs passed three abrupt exits. Charges, completed output and
  attempt counts survive a resumed workflow's interruption. Replaying the accepted
  receipt starts nothing; a fresh command reaches the waiting gate without repeating
  operations. No providers or paid LLM calls were used.
- Chromium **151.0.7922.34** passed the full dashboard and budget scenario, including
  continuation keyboard focus, exact confirmation, mobile layout, next approval and
  preserved draft evidence on reload. Mobile confirmation screenshot inspected.
- Isolated SDK path/pinned-Git consumers and two Mnesia release boots passed. The
  isolated dashboard release served packaged assets with source assets removed.
- The disposable port-4107 browser server was stopped; existing previews were preserved.
- Architecture check: **39 Erlang engine / 12 Elixir product modules**, public SDK
  only. Xref reports **112 unused exports**, including the new public command, and
  no undefined calls. Mix formatting and whitespace checks passed.

Evidence: `/tmp/loom-d3-resume-{eunit,sdk,code,dashboard,host,xref,architecture}.log`,
`/tmp/loom-d3-resume-{sdk,dashboard}-package.log`, `-recovery.log`, `-browser.log`,
`-resume-confirmation-mobile.png` and `-resumed-mobile.png`.
See [workflow continuation](design/workflow-continuation.md) for the exact contract,
legacy registration boundary and remaining limitations.

## 2026-09-17 — D3 durable budget reservations and verified usage

Added opt-in instance `budget_microunits` and operation `reserve_microunits`, with
atomic admission against both instance and workflow `max_cost_microunits` ceilings.
The original envelope pins its reservation. Verified final usage replaces the
reservation exactly once; missing/rejected usage remains unknown and reserved,
including after operation completion/cancellation and restart. Verified overruns
count in full. Private receipt references persist with the accepted usage.

Settlement requires a correlated terminal result, receipt and fresh separate
`settle_usage` authorization. Existing bounded `reconcile` can also inspect missing
usage for a terminal attempt. Those checks preserve accepted output/task/workflow
state and gate evidence, record their own audit metadata, and never rerun work.
Interrupted usage checks retain reservations and require an explicit fresh command.
Budget denial consumes no outstanding-operation slot. Legacy dispatched history
without accounting fails closed rather than being treated as zero usage.

SDK projections and the dashboard **Operation budget** panel distinguish reserved,
released, settled, overrun and denied evidence, including unknown versus verified
zero. **Check usage** uses current host inspection/action authority with exact-attempt
confirmation. The opt-in host fixture uses zero/seven test microunits; it makes no
provider calls. Default host operation remains unbudgeted.

Validation on Elixir 1.20.2 / OTP 29, Linux:

- Native EUnit **78 passed**, SDK **19 passed**, Loom Code **29 passed**, dashboard
  **14 passed**, budget-enabled host **34 passed** — **174 tests** total. Default
  host also passed **33**, excluding the one opt-in budget case. The final wording
  refinement passed all **25** host LiveView tests again.
- Native budget tests cover eight competing admissions on both ETS/Mnesia, cumulative
  workflow limits, missing reservations, legacy accounting, unknown/zero/overrun and
  invalid usage, separate revoked settlement permission, idempotent submission/checks,
  Mnesia reopen and interruption of terminal usage checks. Existing operation-capacity,
  dispatch acknowledgement, authorization and effect recovery regressions remain green.
- Three separate host VMs passed two abrupt exits: three unknown reservations persist,
  recovered receipts charge seven each, budget denial holds despite a free local slot,
  and both the cumulative charges and a new unknown reservation survive another exit.
- Chromium **151.0.7922.34** passed the full dashboard scenario plus opt-in usage
  recovery, keyboard confirmation, draft/gate preservation, reload and mobile layout.
  A focused final check passed the usage-specific heading/button wording. Mobile
  screenshot inspected; no horizontal overflow. Existing packaged styles were reused.
- Isolated SDK path/pinned-Git consumers and two Mnesia release boots passed. Isolated
  dashboard release served packaged assets with source assets removed. Generic release
  closures contain no coding applications.
- Mix formatting, including the host recovery script, and `git diff --check` passed.
  Architecture remains **38 Erlang engine / 12 Elixir product modules**, public SDK
  only. Xref exits 1 with **111 unused exports**, no undefined calls.
- No LLM/provider calls were made. The disposable port-4107 browser fixture was stopped;
  existing preview servers were preserved.

Evidence: `/tmp/loom-d3-budget-{eunit,sdk,code,dashboard,host,xref}.log`,
`/tmp/loom-d3-budget-host-default.log`, `-ui-final.log`,
`/tmp/loom-d3-budget-{sdk,dashboard}-package.log`, `-recovery.log`,
browser log/JSON/final focused log and screenshots under `/tmp/loom-d3-budget-*`.

This completes the [budget and usage checkpoint](design/operation-budgets.md).
Amounts are host-defined microunits, not inferred provider pricing or a physical
billing cap. Scoped admission scans are not fleet throughput qualification. Receipt
correction/backfill, retention/import/restore, persisted retry/repair semantics,
safe continuation and production remote delivery/fencing remain open in D3.

## 2026-09-17 — D3 durable outstanding-operation capacity

Added optional instance `capacity.max_outstanding` (default unlimited, zero closes
new operation admission), separate from local worker leases. The admission transaction
counts durable execution records and stores a reservation or explicit capacity denial
before adapter invocation. Queued and unresolved dispatched work count across restart;
terminal settlement releases capacity without a separate decrement. Unknown and
retry-safe outcomes remain held. Undispatched interrupted queues can release, while
legacy uncertain records with missing dispatch evidence remain conservatively held.

SDK attempt projections and the dashboard **Operation capacity** panel expose held,
released and denied evidence plus the historical finite admission limit. At the ceiling,
the new attempt/step fails before dispatch; no automatic wait/retry/resume is introduced.
Current instance startup configuration owns the ceiling. No cross-scope occupancy,
provider usage or currency cost is inferred from operation counts.

Final validation exposed an intermittent missing-intent recovery failure. A focused
regression reproduced its cause: synchronous `gen_statem` reply actions could acknowledge
dispatch before state-entry persistence ran. Task calls now persist their transition
before replying. Holding the store transaction lock verifies that dispatch cannot be
acknowledged before the intent commits. The regression failed before the fix and passes
with it; all integration/release checks below were repeated after the fix.

Validation on Elixir 1.20.2 / OTP 29, Linux:

- Native EUnit **70 passed**, SDK **18 passed**, Loom Code **29 passed**, dashboard
  **12 passed**, host **33 passed** — **162 tests** total.
- Eight competing admissions with one slot invoke exactly one adapter on both ETS
  and Mnesia. Tests cover invalid/zero configuration, independent instances, queued
  cancellation/restart, live remote cancellation, legacy records, Mnesia reopen,
  revoked recovery evidence, unresolved/retry-safe outcomes and duplicate release.
- Two separate host VMs passed abrupt-exit qualification with a ceiling of three:
  local lost response, acknowledged remote work and lost remote acknowledgement
  remain reserved after restart, block another admission, then release after verified
  inspection. Fresh work can then reach its gate without replaying recovered work.
- Chromium **151.0.7922.34** passed held/released capacity evidence, keyboard recovery,
  mobile/reload and the full dashboard scenario. Mobile screenshot inspected without
  horizontal overflow. Existing styles were reused; no asset changes were required.
- Isolated SDK path/pinned-Git consumers and two Mnesia release boots passed; isolated
  dashboard release served packaged assets with source assets removed. Generic
  releases contain no coding applications.
- Mix formatting (including the recovery script), architecture and `git diff --check`
  passed. Architecture: **37 Erlang engine / 12 Elixir product modules**, public SDK
  only. Xref exits 1 for **111 unused exports**, with no undefined calls.
- No provider/LLM calls were made. The disposable port-4107 fixture was stopped;
  existing preview servers were preserved.

Evidence: `/tmp/loom-d3-capacity-{eunit,sdk,code,dashboard,host,xref}.log`,
`/tmp/loom-d3-capacity-{sdk,dashboard}-package.log`,
`/tmp/loom-d3-capacity-recovery.log`, browser log/JSON and screenshots under
`/tmp/loom-d3-capacity-*`. The dispatch-barrier log records the pre-fix failure;
the final EUnit log includes its passing regression.

This completes the [outstanding-operation capacity checkpoint](design/operation-capacity.md).
Admission currently scans scoped attempts; fleet throughput/indexing/retention are
not qualified. Durable budget/usage settlement, retry schedules, safe continuation,
production remote delivery/fencing and standalone import/restore remain open in D3.

## 2026-09-17 — D3 explicit remote submission adapters

Added opt-in registry `dispatch => submit` and optional operation `submit/2`, while
preserving synchronous `execute/2` as the default. The selected mode is pinned with
the original committed intent. A supervised job linked to the local worker bounds
submission to five seconds/the original deadline. Fresh execute/submit authority
precedes invocation; separate `submit_complete` policy verifies the correlated host
acknowledgement. Confirmed results require bounded opaque work and receipt references.

Verified references persist privately with attempt settlement and reach later
inspection/cancellation through trusted `loom_remote_ref` options. Lost responses
are resolved using original identity; changed references and dispatch modes fail.
Duplicate workflow admission and restart never invoke submit again. Running remote
acknowledgements suspend for explicit recovery. Local timeout/cancellation, including
read-only remote submission, never proves the remote work stopped or resumes a run.

Attempt projections and a new **Remote submission** panel distinguish unconfirmed,
acknowledged and recovered evidence without exposing references/receipts. The host
fixture simulates asynchronous execution in a separate host-owned task and persists
its exact initial acknowledgement, allowing policy to verify it even if completion
wins before native acknowledgement acceptance. It rejects forged references/receipts,
including references smuggled in an uncertain response. Final host evidence remains
separate and atomically tied to its local Mnesia mutation.

Validation on Elixir 1.20.2 / OTP 29, Linux:

- Native EUnit **63 passed**, SDK **18 passed**, Loom Code **29 passed**, dashboard
  **11 passed**, host **33 passed** — **154 tests** total.
- Native tests cover valid acknowledgement, lost response recovery, missing/oversized
  reference, missing/forged receipt, wrong generation, separate/revoked permissions,
  private projections, duplicate admission, reference/dispatch mismatch, cancellation,
  timeout, shutdown and Mnesia reopen with no resubmission. Timeout evidence retains
  the actual submission-timeout reason. Read-only remote cancellation stays uncertain.
- Host/SDK tests cover asynchronous completion, lost acknowledgement, reference privacy,
  confirmation/reload and exact durable acknowledgement verification after completion.
- Two disposable host VMs passed abrupt-exit recovery for three profiles: local lost
  response, acknowledged remote submission and lost remote acknowledgement. Public
  SDK inspection recovers each result with one attempt and a still-suspended workflow.
- Chromium **152.0.7977.82** passed the full dashboard scenario including the new
  submission panel, keyboard outcome inspection, reload and mobile layout. Mobile
  screenshot inspected; no horizontal overflow. Assets rebuilt successfully.
- Isolated SDK path/pinned-Git consumers and two Mnesia release boots passed. Isolated
  dashboard release passed with asset sources removed and packaged assets served.
  No coding applications entered generic releases.
- Formatting and `git diff --check` passed. Architecture remains **36 Erlang engine /
  12 Elixir product modules**, public SDK only. Xref reports **111 unused exports**,
  no undefined calls; its exit is 1.
- No provider/LLM calls were made. The disposable port-4107 browser fixture was stopped;
  existing previews were preserved.

Evidence: `/tmp/loom-d3-remote-{eunit,sdk,code,dashboard,host,xref}.log`,
`/tmp/loom-d3-remote-{sdk,dashboard}-package.log`,
`/tmp/loom-d3-remote-host-recovery.log`, browser log/JSON and screenshots under
`/tmp/loom-d3-remote-*`.

This qualifies the adapter lifecycle and deterministic host boundary, not network
transport or a production remote executor. Production inbox/outbox delivery and
external fencing/cleanup, durable remote capacity/budget accounting, safe retry/resume
and import/restore qualification remain before D3 completion. See the
[remote submission contract](design/remote-submission.md).

## 2026-09-17 — D3 durable host Mnesia effects

Added opt-in native `loom_effects_mnesia` and public `Loom.Effects`: a dedicated
host-owned accepted-operation ledger, atomic mutation/receipt completion and
cancellation fences. The complete original envelope/input digest is bound to the
scoped operation ID; changed generation/attempt/input/settings conflict. Completion
and cancellation take the same lock and retain the first terminal result. Replays
return receipts without repeating a mutation. Missing evidence never implies stopped
work. Callbacks may perform only transactional Mnesia writes in the same database.

The helper creates/verifies a local `disc_copies` table with persisted schema and
capacity, rejects nested transactions, and synchronizes the local log before success.
No receipt/fence eviction occurs; new admission fails at capacity. Callback exceptions,
invalid/oversized output and elapsed deadlines roll back staged host writes. This
qualifies a local host mutation boundary, not remote delivery or external cleanup.

The dashboard host uses the helper for the explicit `fixture.effect` mutation and
writes a draft in the same transaction as its receipt. Both lost-response recovery
and cancellation now retain evidence across restart. Ordinary read-only fixture
operations retain their identities and behavior. Host tests use fresh temporary
Mnesia directories and clean them up; old Agent-only evidence is not reconstructed.

Validation on Elixir 1.20.2 / OTP 29, Linux:

- Native EUnit **56 passed**, SDK **17 passed**, Loom Code **29 passed**, dashboard
  **11 passed**, host **30 passed** — **143 tests** total.
- Native coverage includes atomic host writes/receipts, twenty completion/cancellation
  races, late completion fencing, concurrent admission at the last capacity slot,
  binding mismatches, missing evidence, nested transactions, deadline/output/callback
  rollback and incompatible schemas/layouts. Three disposable VMs abruptly halt after
  acknowledged completion/cancellation and during a staged mutation; reopening preserves
  committed host rows/receipts/fences with no partial mutation or automatic replay.
- SDK tests use the public helper across Mnesia reopen. Host tests verify real draft
  writes, both race outcomes, missing evidence and receipt-service restart.
- `scripts/check_host_effect_recovery.py` passed: two separate host VMs recover a
  lost draft response after abrupt exit through authorized SDK outcome inspection.
  The run stays suspended with one attempt and duplicate inspection receipt replay.
- Chromium **152.0.7977.82** passed the full dashboard scenario against the durable
  fixture, including outcome checks, external cancellation, keyboard confirmation,
  mobile and reconnect. Mobile evidence screenshot inspected; no horizontal overflow.
- Isolated SDK path and pinned-Git consumers passed, including two Mnesia release
  boots. Isolated dashboard release passed with asset sources removed and packaged
  assets served. No coding applications entered the generic releases.
- Formatting and `git diff --check` passed. Architecture remains **36 Erlang engine /
  12 Elixir product modules**, public SDK only. Xref has **111 unused exports**
  (including the five new host-facing functions), no undefined calls; its exit is 1.
- No provider/LLM calls were used. The disposable browser server on port 4107 was
  stopped after qualification; existing previews were preserved.

Evidence: `/tmp/loom-d3-receipts-{eunit,sdk,code,dashboard,host,xref}.log`,
`/tmp/loom-d3-receipts-{sdk,dashboard}-package.log`,
`/tmp/loom-d3-receipts-host-recovery.log`, browser log/JSON and screenshots under
`/tmp/loom-d3-receipts-*`.

D3 remains in progress: remote submission and external inbox/outbox delivery/fencing,
persistent budgets/retry admission, safe continuation and import/restore qualification
remain open. The [host effect contract](design/host-effect-boundary.md) documents
retention, callback and local-log boundaries; no cross-system exactly-once claim.

## 2026-09-17 — D3 explicit external cancellation

Added strict native `cancel_effect`, SDK facade/builder, optional operation `cancel/3`
and opt-in dashboard **Stop external work** confirmation. Admission atomically records
cancellation intent, command receipt, pending recovery and actor/attempt/revision audit.
Separate action and result permissions apply; final outcomes require correlated,
bounded host evidence. A completed operation stays completed when it wins the race.
A cancellation request, callback timeout or local worker death never proves an
external effect stopped. Runs remain suspended after all outcomes.

One accepted cancellation command is allowed per attempt. Replay returns its receipt
without another callback; restart preserves intent and marks in-flight recovery
interrupted. Later explicit inspection can settle evidence. Cancellation and inspection
share eight jobs per instance, five seconds per job and 32 recovery actions per attempt.
Original adapter capability is pinned; old attempts do not gain cancellation through
an upgrade. Production hosts own the atomic effect fence and durable receipt boundary.

Validation on Elixir 1.20.2 / OTP 29, Linux:

- Native EUnit **49 passed**, SDK **16 passed**, Loom Code **29 passed**, dashboard
  **11 passed**, host **29 passed** — **134 tests** total.
- Native tests cover replay and cross-command conflicts, scope/revision/attempt
  rejection, separate authority, receipt/identity/output rejection, terminal versus
  unresolved outcomes, capability compatibility, timeout and Mnesia restart. An
  interrupted cancellation is never re-sent, and verified evidence survives another boot.
- Host tests cover exact-attempt confirmation, forged browser targets, read-only and
  revoked permission, native denial, completion winning cancellation, and reconnect.
  The bounded ephemeral host fixture tests both cancellation/completion orderings,
  twenty concurrent races, late completion fencing, duplicate requests and missing
  or wrong-generation evidence. No real external executor is qualified by this fixture.
- Chromium **152.0.7977.82** passed the full dashboard scenario, including keyboard
  external cancellation, mobile confirmation, retained request/outcome after reload,
  and a still-suspended run. Mobile screenshot inspected; no horizontal overflow.
- Architecture check passed: **35 Erlang engine / 12 Elixir product modules**, SDK only.
  Formatting, asset rebuild and `git diff --check` passed. Xref reports **106 unused
  exports** (including the new public entrypoint), no undefined calls; its exit is 1.
- Isolated SDK path/pinned-Git consumers and two Mnesia release boots passed.
  Isolated dashboard release passed with asset sources removed and packaged assets served.
- No paid providers, direct LLM APIs or Codex calls were used. The disposable port-4107
  browser fixture was stopped; existing preview servers were preserved.

Evidence: `/tmp/loom-d3-cancel-{eunit,sdk,code,dashboard,host,xref}.log`,
`/tmp/loom-d3-cancel-{sdk,dashboard}-package.log`, browser log/JSON and
`/tmp/loom-d3-cancel-external-cancellation{,-mobile}.png`.

D3 remains in progress. Remote submission, durable host fence/inbox/outbox helpers,
persistent budgets/retry admission, safe continuation and import/restore qualification
remain open. See the [recovery contract](design/effect-reconciliation.md).

## 2026-09-17 — D3 authorized outcome inspection

Implemented native `reconcile`, SDK builders/facade and optional operation `inspect/2`.
An uncertain attempt in a suspended workflow can now be checked against existing
host evidence. Admission commits its command receipt and pending check atomically;
supervised jobs recheck authority and validate the original scope/attempt/generation,
adapter identity and bounded result. Final/retry-safe observations need a receipt
verified by the separate `reconcile_complete` policy. Confirmed final outcomes settle
the attempt/task but never resume or retry the workflow.

Checks are limited to eight concurrent jobs per instance, five seconds per job and
32 checks per attempt. Duplicate/late job results are ignored. Restart marks pending
checks interrupted; replay retains the original acknowledgement without another
inspection. Confirmed evidence and command receipts survive a fresh Mnesia instance.

The dashboard's opt-in **Check outcome** action binds confirmation to the selected
attempt and revision. It shows checking, failed/interrupted and confirmed evidence,
including after reconnect. The example host records a bounded ephemeral fixture
receipt before simulating a lost response; lookup never invents missing evidence.
Production host persistence and remaining boundaries are explicit in the
[inspection contract](design/effect-reconciliation.md).

Validation on Elixir 1.20.2 / OTP 29, Linux:

- Native EUnit **44 passed**, SDK **15 passed**, Loom Code **29 passed**, dashboard
  **11 passed**, host **22 passed** — **121 tests** total.
- New coverage includes replay/conflicts, scope/attempt binding, invalid generations,
  forged/missing receipts, output bounds, adapter mismatch, legacy unsupported
  attempts, authority revocation, duplicate results, capacity/check limits, timeout,
  interruption, durable evidence/replay and no automatic continuation.
- Chromium **151.0.7922.34** passed the expanded full dashboard scenario, including
  keyboard outcome confirmation, recovered output, reconnect and mobile layout.
  The final mobile recovery panel was visually inspected; no page errors or overflow.
- SDK path/pinned-Git consumers and two Mnesia release boots passed. The dashboard
  isolated release served rebuilt CSS with source assets removed, without coding
  applications. Formatting, asset build and architecture checks passed (35 generic
  Erlang modules / 12 Elixir product modules). Xref reports **105 unused exports**
  and no undefined calls. No live LLM provider or API calls were used.

Evidence: `/tmp/loom-d3-reconcile-{eunit,sdk,code,dashboard,host,xref}.log`,
`/tmp/loom-d3-reconcile-{sdk,dashboard}-package.log`,
`/tmp/loom-d3-reconcile-browser.log`, `/tmp/loom-d3-reconcile-browser.json`, and
`/tmp/loom-d3-reconcile-reconciliation{,-mobile}.png`.

**D3 remains in progress.** This is outcome inspection, not remote submit/cancel or
effect fencing. Safe retry/resume, persisted budgets, standalone import/restore and
durable host effect/receipt helpers remain open.

## 2026-09-17 — D3 atomic storage foundation

Added conditional commits and backend capability reporting. Mnesia transactions
commit state, ordered events, dispatch intents and command receipts together, with
a local log synchronization before acknowledgement. ETS stages writes and serializes
access but explicitly offers no durability or crash recovery. Admission persists the
whole graph; task/attempt transitions and gate decisions update their projections
atomically. Snapshot/evidence/event reads are coherent after current authorization.
No-op coordinator updates no longer consume revisions or stale fresh commands.

Scoped schema version 1 upgrades unversioned generic records after creating a
Mnesia backup, preserving scopes, identifiers and counter ordering. Future versions
fail closed. Existing standalone tables are preserved; importing those into a scope
and restore qualification remain open. Migration requires old writers to be stopped.

Validation on Elixir 1.20.2 / OTP 29, Linux:

- Native EUnit **37 passed**, SDK **14 passed**, Loom Code **29 passed**, dashboard
  **11 passed**, host **20 passed** — **111 tests** total.
- Added competing conditional commits, injected transaction failures, exact gate
  decision races, cancellation concurrent with completion, parallel step admission,
  scoped schema migration/backup and future-version rejection coverage.
- Three disposable Erlang VMs verify acknowledged state/receipt/intent/event survival,
  rollback of writes interrupted inside a transaction, and counter continuity after
  abrupt halt without orderly Mnesia shutdown. This qualifies the local intact-disk
  profile, not power loss, replicated failover or storage loss.
- SDK path/pinned-Git consumers and two Mnesia release boots passed. The isolated
  dashboard consumer served compiled assets with asset sources removed and no coding
  applications in its release.
- Chromium **151.0.7922.34** passed the full dashboard browser scenario, including
  activity/reconnect, disclosure state, artifact download, mobile layout and operator
  approval/rejection/cancellation. No paid provider or direct LLM API calls were used.
- Architecture and diff checks passed. Xref reports **104 unused exports**, including
  public/native compatibility entry points, with no undefined calls.

Evidence: `/tmp/loom-d3-{eunit,sdk,code,dashboard,host,xref}.log`,
`/tmp/loom-d3-{sdk,dashboard}-package.log`, `/tmp/loom-d3-browser.log`, and
`/tmp/loom-d3-browser-browser.json`.

**D3 remains in progress.** Reconciliation/fencing, persistent retry and budget
semantics, standalone import/restore qualification and dashboard recovery actions
are not implemented by this checkpoint. Unknown effects still suspend without replay.

## 2026-09-17 — Preserve disclosure state during dashboard refresh

Reproduced Run identity opening and then closing after two live patches on an
active run. Native `details.open` was being removed by server DOM updates. Run
identity, attempt input, decision records and activity metadata now use stable
identity-scoped DOM IDs and ignore patches to only the `open` attribute. Contents
and permission-driven removal remain live.

Dashboard **11 passed**; host **20 passed**. Chromium **151.0.7922.34** passed the
full dashboard scenario, including a new regression that opens Run identity with
the keyboard, checks both identity/input across two actual patches, closes them,
and verifies they remain closed through two further patches. Formatting and diff
checks passed. Evidence: `/tmp/loom-disclosures-{dashboard,host,browser}.log`.

## 2026-09-17 — D2 complete: provider qualification and final acceptance

D2's [acceptance matrix](d2-qualification.md) is complete. Added provider-specific
CLI streaming profiles, bounded structured-envelope framing and safe public event
selection for Codex, Claude, OpenCode, Vibe and Antigravity. Provider results use
their own final-message shapes and completion markers where available. Failed CLI
processes no longer return raw provider stdout/stderr into operation error evidence.

Validation on Elixir 1.20.2 / OTP 29, Linux:

- Native EUnit: **31 passed**; SDK: **14 passed**; Loom Code: **29 passed**;
  dashboard: **11 passed**; host: **20 passed** — **105 tests** total.
- New offline process checks cover all five provider profiles, split and >2 KiB
  JSON envelopes, output before process exit, exclusion of private reasoning and
  raw tool content, terminal failures/denials, incomplete responses, invalid final
  responses, capture callback failures and sanitized output-limit/timeout errors.
- Live **Codex CLI 0.153.4**, using the existing ChatGPT login: plan/code/review all
  passed through Loom Code and the native engine, with 9/13/9 stored activity
  records. Each stage exposed provider activity while running and identical
  records after cursor reconnect. The validation subprocess produced one redacted
  record. Workflow stopped at host approval and left the original branch intact.
  No direct LLM API calls, API-key billing or other live providers were used.
- Chromium **151.0.7922.34** passed the full D2/D1 scenario: actual subprocess
  activity, redaction, follow/pause, reconnect without loss/duplication within
  retention, text/level filters, attempt bookmarks, scoped keyboard artifact
  download, mobile layout and operator actions. Desktop/mobile activity screenshots
  were inspected; no page errors or horizontal overflow were observed.
- Isolated SDK path/Git consumers and two Mnesia release boots passed. The
  dashboard Git-consumer release served compiled assets with source assets removed.
  The Loom Code production release built successfully. Existing dependency warning
  in `phoenix_template` remains.
- Architecture boundary passed: 34 Erlang engine modules and 12 Elixir product
  modules using only the public SDK. Formatting/diff checks passed. Xref still
  reports 100 unused exports, including public APIs, and no undefined calls.

The qualification matrix records the precise provider/version and retention limits.
D2 completion does not imply live qualification of every provider or production
scale/recovery guarantees. D3 is the next milestone and has not started.

Machine-local evidence: `/tmp/loom-d2-{eunit,sdk,code,dashboard,host,xref}.log`,
`/tmp/loom-d2-{sdk,dashboard}-package.log`, `/tmp/loom-d2-code-release.log`,
`/tmp/loom-d2-live-cli-final.log`, `/tmp/loom-d2-browser.json` and `/tmp/loom-d2-activity*.png`.

## 2026-09-17 — Scoped host artifact links (third D2 slice)

Added an optional dashboard artifact catalog callback bound to a successfully
authorized workflow/step/attempt. Catalogs contain at most 20 labels and local
paths; malformed entries, unsafe destinations and callback failures expose no
links or host error details. The demo host materializes a JSON report from available
bounded output and rechecks the current session, native attempt read and artifact
permission on every download. Responses use attachment and no-store headers.

Validation on Elixir 1.20.2 / OTP 29, Linux:

- Dashboard: **11 passed**. New cases cover opt-in behavior, identity forwarding,
  label escaping, field filtering, catalog/string bounds, unsafe URLs and callback
  errors/exceptions. Empty and unavailable catalogs remain distinct.
- Host: **20 passed**. Reports carry the selected identity and output, survive
  reconnect and reject mismatched workflow/step/attempt IDs, unknown artifacts,
  foreign scopes and unauthorized sessions. Saved URLs fail after either native
  read or artifact permission revocation, and refresh removes rendered links.
- Chromium **151.0.7922.34** passed keyboard download with matching report identity
  and content, plus existing graph, activity, reconnect and operator-action checks.
  Desktop/mobile evidence screenshots were inspected; no page errors or horizontal
  overflow were observed.
- Compiled assets rebuilt. The isolated pinned-Git consumer/release check passed
  after removing source assets, serving packaged CSS/hooks and host JavaScript.
- Architecture boundary, formatting and diff checks passed. No engine, SDK or
  coding adapter behavior changed; their separate suites were not rerun.

Limits: catalogs/download routes and artifact bytes remain host-owned. The demo
report is available only for inline output and is not a persistent artifact store,
full-output retrieval API or product-specific renderer. Synchronous host callbacks
must enforce ownership and return promptly. Broader provider qualification remains;
D2 is not marked complete.

Machine-local evidence: `/tmp/loom-artifacts-{dashboard,host,package}.log`,
`/tmp/loom-artifacts-browser.json` and `/tmp/loom-artifacts-evidence*.png`.

## 2026-09-17 — Bounded live execution activity (second D2 slice)

Added opt-in native activity capture, an authorized cursor query, acknowledged SDK
subscriptions, process line framing and dashboard follow/pause plus text/level
filters. A callback bound to the executing worker invokes the host redactor before
any storage write. Activity uses a separate instance-scoped record and does not
enlarge workflow snapshots or advance workflow revisions. Disabled instances keep
their original operation options unchanged. Loom Code forwards validation output
lines and explicitly allowlisted public provider lifecycle labels.

Validation on Elixir 1.20.2 / OTP 29, Linux:

- Native EUnit: **31 passed**. New coverage includes foreign callback callers,
  revoked append/read permission, malformed records/cursors, redactor exception
  and invalid-return denial, content-free withheld records, scope/step isolation,
  cursor pagination and Mnesia reopen with redacted history intact.
- Producer bound fixture attempted 1025 appends: 1024 were accepted; subsequent
  capture was rejected. Only sequences 961–1024 remained, with an explicit gap and
  capture-limit flag. For this fixture's 2048-byte text records, the encoded query
  response was below 256 KiB. SDK line framing consumed 1000 × 1024-byte chunks
  without retaining an overlong line and withheld its entire tail.
- SDK: **13 passed**, covering one unacknowledged page (including the initial
  empty metadata page), cursor reconnect, invalid/cross-process acknowledgments,
  revocation, subscriber death, split UTF-8/secret boundaries and callback errors.
- Loom Code: **17 passed**, including output before a real process finishes,
  capture-error reporting, exclusion of reasoning/raw tool content and existing
  process-tree/effect recovery regressions. No paid provider was invoked.
- Dashboard: **8 passed**; host LiveView: **17 passed**. A deterministic Python
  process emits 12 records with a synthetic token replaced before storage. Tests
  cover frozen paused records, resume, reconnect without duplicates, filters,
  bookmarked pause mode, forged events, revocation and a 64-record rendered window
  after an 80-record burst. HTML text and structured metadata remain escaped.
- Chromium **151.0.7922.34** passed real process capture/redaction, pause/resume,
  all 12 records after disconnect/reconnect, level filtering and mobile activity
  layout, plus existing graph/operator-action checks. Desktop and mobile screenshots
  were visually inspected; no page errors or horizontal overflow were observed.
- Isolated path/pinned-Git SDK consumers and two Mnesia release boots passed. The
  dashboard pinned-Git release served compiled assets after source asset removal.
  Existing dependency warning in `phoenix_template` remains.
- Architecture boundary and formatting/diff checks passed. Xref reports **100
  unused exports**, including SDK-facing APIs, and no undefined calls (exit 1 for
  warnings).

Limits: retention is the latest 64 records per attempt; each submitted/redacted
record is limited to 4096 encoded bytes with at most 2048 text bytes. Capture stops
at 1024 accepted records. These are per-attempt bounds, not fleet-wide storage or
throughput qualification. There is no time-based deletion policy. Host redactors
are trusted synchronous callbacks, not universal secret detectors or a sandbox.
Paused browser windows are not durable: remount rebuilds retained history while
preserving filters/pause mode. Legacy input/output/log excerpts are not retroactively
redacted. Unknown provider events are ignored; live provider qualification and scoped
artifact links remain. D2 is not marked complete, and no recovery/retry claims changed.

Machine-local evidence: `/tmp/loom-activity-{eunit,sdk,code,dashboard,host,xref}.log`,
`/tmp/loom-activity-{sdk,dashboard}-package.log`, `/tmp/loom-activity-browser.json`
and `/tmp/loom-activity-activity*.png`.

## 2026-09-17 — Dashboard attempt evidence (first D2 slice)

Added the authorized native `attempt_get` query and `Loom.attempt/5`, plus a
selectable dashboard attempt timeline with persisted input, correlated output,
failure details, timing and literal search over captured log excerpts. Attempt and
search selection survive bookmark/reconnect. Snapshot projections show the latest
five attempts and total count; separate evidence reads bound input/output and log
tails to 16 KiB each. Missing, omitted, null and invalid UTF-8 values remain distinct.

Validation on Elixir 1.20.2 / OTP 29, Linux:

- Native EUnit: **29 passed**, including workflow/step/attempt isolation, malformed
  queries, revoked reads, bounded evidence, UTF-8 boundary handling, omitted-value
  digests, private receipt exclusion, missing historical input and latest-attempt
  projection. Mnesia recovery preserves the exact dispatch input.
- SDK: **9 passed**; Loom Code regression suite: **15 passed**.
- Dashboard: **7 passed**; host LiveView: **14 passed**. Evidence is escaped,
  search remains literal and scoped to its excerpt, malformed/cross-step browser
  targets cannot expose unrelated attempts, and revocation clears the inspector.
- Chromium **151.0.7922.34** passed the existing operator-action/graph checks plus
  keyboard attempt selection, evidence/search bookmarks and mobile evidence
  layout. Desktop/mobile screenshots were visually inspected; no page errors or
  horizontal mobile overflow. The browser fixture's preformatted-text selector
  was updated to target visible output after input became a collapsed section.
- SDK path/pinned-Git consumer builds and two Mnesia release boots passed. The
  dashboard pinned-Git release served packaged assets after source asset removal.
  The dashboard release's existing `phoenix_template` dependency warning remains.
- Architecture boundary, package formatting and `git diff --check` passed.
  Xref reports **99 unused exports** and no undefined calls (exit 1 for warnings).

This completes bounded attempt inspection, not D2. No producer capture, stream
cursor/append contract, retention policy, automatic redaction, follow-tail/pause or
artifact retrieval was added. The fixture browser correctly shows absent logs;
native/component tests supply captured log records. Existing captured bytes report
unknown redaction. No paid providers or external logging services were used.

Machine-local evidence: `/tmp/loom-evidence-eunit.log`,
`/tmp/loom-evidence-xref.log`, `/tmp/loom-evidence-code.log`,
`/tmp/loom-evidence-sdk-package.log`, `/tmp/loom-evidence-dashboard-package.log`,
`/tmp/loom-evidence-browser.json` and `/tmp/loom-evidence-evidence*.png`.

## 2026-09-17 — Dashboard operator actions and competitive roadmap

Preserved the dashboard's visual language and added host-opt-in approval, rejection
and cancellation through the public SDK. Confirmation binds the server-owned
command to the reviewed revision, candidate and evidence. Native event data now
records the actor, command ID, expected revision and decision bindings or actual
cancellation reason. The [dashboard roadmap](design/dashboard-roadmap.md) records
the dated Oban Pro/Web and Hatchet baseline and subsequent engine/UI deliveries.

Validation on Elixir 1.20.2 / OTP 29, Linux:

- Native EUnit: **28 passed**, including exactly one decision audit event on replay.
- SDK: **8 passed**; Loom Code: **15 passed**.
- Dashboard package: **4 passed**; dashboard host: **13 passed**. New checks cover
  approvals/rejections/cancellation, forged browser fields, revoked UI permissions,
  native-policy denial, failed receipt issuance, stale confirmation, malformed
  cancellation input and duplicate submission. Package tests verify that retrying
  a prepared command preserves its command ID, receipt and reason.
- Chromium **151.0.7922.34** passed filters/bookmarks, graph selection/pan/zoom,
  disconnected progress/catch-up, remount, mobile layout, approval with keyboard
  focus, rejection and cancellation with a reason. Desktop and mobile confirmation
  screenshots were visually inspected; no browser errors were recorded.
- Compiled CSS rebuilt. An independent pinned-Git consumer compiled and served its
  Mnesia release after asset sources were removed. It includes no coding apps.
  The initial strict compile found a missing host callback annotation; after the
  fix the complete check passed. The pre-existing `phoenix_template` dependency
  warning remains; the host compiles with `--warnings-as-errors`.
- Architecture boundary, Elixir formatting and `git diff --check` passed.

Limits: state, events and command receipts still use separate writes; this is not
crash-atomic audit qualification. Cancellation acceptance does not prove an
external effect stopped. Retry preservation is local to a surviving LiveView, not
a durable browser command queue. Demo receipts use an ephemeral signature key;
production hosts own their identity and durable receipt services. No retry/replay
controls, live log streaming, fleet metrics or scale/competitor benchmarks were
added, and no paid agents were invoked.

## 2026-09-17 — Native Elixir Loom Code replacement

Replaced the mixed-language compatibility application with 11 Elixir modules on
`loom_elixir`. Removed its 69 Erlang modules, private records/store/scheduler,
legacy RPC transports and corresponding legacy fixtures/tests. The retained C
helper provides Linux process-tree cleanup. Root Rebar builds only the 33 generic
Erlang modules. [ADR 0006](../internal/decisions/0006-native-elixir-loom-code.md) records scope,
compatibility changes and the deliberately conservative effect profile.

Validation on Elixir 1.20.2 / OTP 29, Linux:

- Architecture boundary check passed: generic engine, Elixir product, public SDK
  calls only, no product workflow persistence or task lifecycle.
- `rebar3 eunit`: **28 tests passed**. Effect coverage includes all three effectful
  classes, exact persisted envelopes, valid/forged receipts, malformed results,
  callback exceptions, revoked authority, uncertain active cancellation and safe
  cancellation of queued effects before invocation.
- Loom Code `mix test`: **15 tests passed**. Real temporary Git worktrees cover
  repair, skipped later rounds, review tampering, exact-candidate gate decisions,
  publication, direct-SDK approval bypass rejection, process-backed cancellation,
  provider failure, receipt binding, CLI contracts and process-tree cleanup.
- The product suite starts a separate BEAM/Mnesia process, kills it with SIGKILL
  after an external effect begins and verifies recovery suspends the acknowledged
  attempt without invoking it again. No paid model is called.
- SDK `mix test`: **8 passed**; dashboard host `mix test`: **7 passed**.
- Independent SDK path/pinned-Git consumer tests and two-boot Mnesia release passed
  with the C compiler disabled. Independent dashboard pinned-Git release passed
  after asset sources were removed. Both releases exclude Loom Code.
- Production Loom Code Mix release built and booted. Its application module list
  contains only Elixir modules; the old scheduler, store and CLI are absent. The
  packaged C guard successfully executes a bounded fixture command.
- Formatting and `git diff --check` passed. `rebar3 xref` completed with unused
  export warnings for dynamically invoked/public APIs; no undefined calls.

Limitations: this does not complete atomic state/event/receipt transactions,
automated reconciliation/resume, durable budget accounting or distributed fencing.
The crash check covers local Mnesia log recovery, not power-loss or cluster-loss
survival. New CLI provider profiles have deterministic contract tests, not renewed
live-provider qualification. Legacy tables are left untouched and are not migrated.
Legacy CLI/TUI/MCP, dynamic graph expansion, interactive questions and post-merge
acceptance are not part of the replacement. Historical results below apply to their
recorded implementations and must not be read as current feature qualification.


Consolidated evidence from the September 9–11, 2026 acceptance and model investigations.
This is a historical record, not a current benchmark or compatibility matrix.
[Testing](../internal/testing.md) contains the reproducible commands and current runner options.

## Loom Code extraction — September 17, 2026

The generic library and coding application are now separate source/build boundaries.
`packages/loom_code` owns coding modules, schemas, agents, runtime, CLI/TUI, fixtures
and acceptance tooling, with a Mix entry point and `Loom.Code` Elixir facade.

- **333 Erlang tests passed**, preserving the relocated coding suite and adding
  generic store isolation and pre-extraction record compatibility checks.
- **8 SDK, 7 dashboard-host and 1 Loom Code Elixir tests passed**.
- The architecture check found **33 generic modules and 69 coding modules**, with
  no engine-to-product references and no coding calls into native workflow internals.
- Clean path and pinned Git SDK consumers passed. Their Mnesia release completed
  two boots with explicit orderly shutdown and no coding modules available.
- The pinned Git dashboard consumer release compiled/served packaged assets with
  the coding application excluded.
- The relocated CLI/MCP deterministic fixture passed stdio and OpenCode discovery
  checks without running a model.
- Both Rebar coding packaging commands passed; the independent Mix `loom_code`
  release booted and exercised its Elixir facade. Xref reported no undefined calls.

This extraction does not qualify abrupt-VM durability or mutate-through-SDK behavior.
The existing coding runner remains application-private compatibility code, reusing
generic worker/job primitives; its migration to SDK effects and removal is explicitly
required by [ADR 0005](decisions/0005-loom-code-application.md). No paid coding agents
were invoked for this extraction.

## Embedded dashboard checkpoint — September 17, 2026

Slice 05 adds an optional Phoenix LiveView package and a runnable host over the
same SDK/native workflow fixture. Validation on Linux, Elixir 1.20.2 / OTP 29,
Phoenix 1.8.14 / LiveView 1.2.12:

- **331 Erlang tests, zero failures**, including filtered pagination and bounded
  attempt/timing projections with terminal duration frozen.
- **8 SDK tests, 1 dashboard graph test and 7 host integration tests passed**.
  Host checks cover session/native authorization and revocation, escaped output,
  bookmarks, candidate evidence, history paging, view teardown and reconnect.
- Formatting checks passed in both new Mix projects; compiled Tailwind CSS, graph
  hooks and the fixture's Phoenix client were rebuilt from the lockfile.
- Chromium **151.0.7922.34** passed list filters/bookmarks, step selection, pan/zoom,
  workflow progress during disconnection, catch-up, remount and mobile layout.
  Desktop and mobile screenshots were visually inspected.
- A clean consumer fetched an exact commit from a temporary local Git snapshot.
  After removal of the original snapshot and asset source directories, its release
  compiled and served the rendered dashboard, package CSS/hooks and host JS with
  Mnesia. No Node/Tailwind build or coding runtime applications were needed.

The dependency `phoenix_template` emitted an Elixir 1.20 bitstring pinning warning;
Loom's new code compiled without warnings. The dashboard is read-only and uses
bounded queries plus acknowledged cursor subscriptions. These checks qualify this
fixture and packaging path, not large-scale performance, atomic crash recovery,
external effects or production readiness. Atomic Mnesia transitions remain slice 06.

## Evidence boundaries

| Check | What a pass establishes |
| --- | --- |
| Component tests and packaging | Internal contracts, deterministic behavior, and build wiring |
| Response probe | One provider request returned the expected text |
| Direct OpenCode coding fixture | Native tools edited, verified, and committed the required files |
| Full Loom coding fixture | Planning through reviewed, approved integration and notification |
| MCP fixture | Scoped communication, operator resolution, and worker resumption |

These checks cover different behavior. A process exiting zero, a single native tool
call, or successful MCP discovery does not establish the complete coding workflow.

## Phase 4 per-task restart reconciliation — September 14, 2026

The updated suite passed **294 tests, zero failures** in 9.1 seconds. Default `xref`
reported zero undefined calls and 109 unused-export warnings (109, not the prior
110 — new exports here are all reached by real callers). `rebar3 escriptize` and
`rebar3 release` both succeeded.

The previous two entries made a restart land on a safe, halted outcome —
`failed`/`interrupted`, evidence preserved, nothing replayed — regardless of
whether anything risky was actually in flight. This closes the gap the PRD
names explicitly: "reconcile existing local processes and uncertain outcomes
before retrying... avoid duplicate execution... expose cases that cannot be
reconciled safely" — resume what's safe, escalate only what's genuinely
uncertain.

Reading `loom_task.erl` before designing anything found two things that made
this smaller and safer than it first looked, not assumed:

- `loom_task:init/1` always forced a task to `created` -> `waiting_dependencies`
  regardless of what status was passed in, so "resume at last-known status"
  needed a real (small) change there — a separate `{resume, Task, Owner}`
  init clause that starts the gen_statem directly in `Task#task.status`.
- gen_statem's `state_enter` (already in `callback_mode/0`) does the rest for
  free: entering any state — including the first one `init/1` returns — runs
  that state's own `enter` clause, which already unconditionally persists and
  notifies the owner (`persist_and_log/2`/`notify_owner/2`). `loom_project_coordinator`
  fans out every `{task_status, ...}` message to subscribers regardless of
  origin. So a task resumed directly into, say, `validating` makes the
  scheduler react exactly as it would to a fresh transition, with **no
  changes needed to the scheduler, review coordinator, repair coordinator,
  question coordinator, or acceptance coordinator.**

The only state needing new logic is `running`: entering it doesn't itself
trigger a worker dispatch (that happens on `ready`), so a task resumed
straight into `running` would sit stuck forever, and it's the only state
where a coding agent was ever free to mutate the git worktree — the one place
genuine uncertainty exists. New `loom_task_reconciliation:reconcile/1` inspects
a `running` task's worktree with the same `loom_repo_manager:commits_since/2`
and `diff/1` primitives `loom_review_coordinator` already uses for review
evidence: clean (no commits since `base_commit`, no uncommitted diff) resumes
as `ready`; any evidence of change, a missing worktree, or a failed git call
all escalate to `escalated_for_human_review` — fail closed, not open.
Every other status resumes verbatim.

`loom_project_coordinator`'s restart guard now reconciles every stored task
this way and brings the project back `active`, falling back to the
pre-existing `failed`/`interrupted` halt only if reconciliation itself throws
(a store error, not an individual task being unsafe) — this is deliberately
narrower than the original halt-on-any-restart behavior, not a different
mechanism: same `initialize_project/3` entry point, same fallback outcome
when needed. Acceptance-enabled projects and their in-flight assessment
rounds are untouched — that stays a materially different, still-open problem
(an assessor job, not a task).

Verified in layers: `loom_task_tests` covers resuming directly into every
non-`running` status and confirms prior history isn't reset; `loom_task_reconciliation_tests`
covers the git decision logic against real repositories (clean, new commit,
uncommitted change, missing worktree); `loom_project_coordinator_tests` covers
the full restart-and-reconcile flow for a `ready` task, a `running` task with
no worktree, and `running` tasks with real clean/dirty worktrees, plus a
regression check that the acceptance-enabled path is untouched. Beyond that,
a throwaway end-to-end script (not committed, like the prior entries' checks)
drove the real boot path with `loom_store_mnesia`, a real git repo, and a
full stop of every application including `mnesia`: a `running` task with a
clean worktree came back `active`/`ready`; the same scenario with a commit
made before the simulated crash came back `active` with that task
`escalated_for_human_review`.

This is not full restart safety end to end: reconciliation looks only at git
worktree evidence, not whether an OS-level process is still alive (already
covered separately for a live one_for_all restart by `loom_job_sup` and
capacity reconciliation, and moot for a full node restart, which kills
everything). Reconciling an in-flight objective-acceptance round remains
open.

## Full local Ollama workflow attempt — September 16, 2026

Attempts to close the "full local workflow not demonstrated" caveat on the
"Optional Ollama structured planner and reviewer" delivery row. **The attempt
did not pass**, and the failure is fully characterized: it is a local-model
limitation, not a Loom defect, matching this project's own accepted
"has not passed complete coding acceptance" outcome type for the easier,
cloud-planned Phi-4 diagnostic.

New [`run_local_acceptance.py`](../internal/testing.md#provider-and-phi-diagnostics) wires
`loom_planner_adapter_ollama` and `loom_review_adapter_ollama` — not just the
coding worker — to a private Ollama server, alongside the existing
`phi4-mini-loom` OpenCode worker profile from `run_phi4_acceptance.py`, using
the smallest proven-reliable objective (the existing toy counter/CHANGELOG
fixture) to keep risk concentrated on "can a local model plan/review this at
all," not on a harder coding task. `qwen3.5:4b` (9.7B, Q4_K_M, already
installed) was chosen for planning/review as the most capable local model
available, over the smaller coding-tuned `qwen2.5-coder:1.5b`.

**The run failed at the very first step**: initial planning. Loom's own
error, `{planner_adapter_failed, missing_structured_output}`, meant
`loom_ollama:generate/3`'s request to `/api/chat` returned content that
decoded as JSON but matched none of `loom_planner_adapter_claude:decode_output/1`'s
recognized shapes (no `tasks`, `structured_output`, `result`, or `decision`
key) — the same decoder Ollama's adapter reuses from the Claude adapter.

Diagnosed directly, not guessed: reproduced the exact request
`loom_ollama:generate/3` sends (dumped the real planning schema and prompt,
replayed via `curl` against a private server with the same
`OLLAMA_FLASH_ATTENTION`/`OLLAMA_KV_CACHE_TYPE=q8_0` settings the script
uses) to inspect the raw response directly:

- **`qwen3.5:4b`, `think: false`** (the production code's hardcoded setting
  in `loom_ollama.erl`): the model **ignored the supplied JSON schema
  entirely**, returning a markdown-fenced ` ```json ` block with a
  self-invented shape (`task`/`steps`/`expected_output`) that shares no
  keys with the schema it was constrained to. This is the exact, reproducible
  cause of the production failure.
- **`qwen3.5:4b`, `think: true`** (tested as a follow-up hypothesis, not
  something `loom_ollama.erl` currently supports configuring): worse, not
  better — the model entered a visibly pathological reasoning loop
  ("Wait, I need to make sure I don't violate the 'no schema provided'
  constraint... Okay, let's draft the response." repeated dozens of times,
  apparently unable to recognize that the schema *was* supplied via the
  `format` field rather than inline prompt text) and exhausted the entire
  4096-token budget (`done_reason: "length"`) without ever emitting content —
  727 real seconds of CPU-bound generation for zero usable output.
- **`qwen2.5-coder:1.5b`**: inconclusive, not a clean second data point —
  the private Ollama runner crashed ("model runner has unexpectedly stopped")
  when this request was fired immediately after the 727-second `qwen3.5`
  call above, under real memory pressure on a host with only ~6.6 GiB free
  at the time from unrelated concurrent load. Not retested in isolation;
  this is not evidence the smaller model would also fail the schema check.

No production code was changed in response to this finding — that would be
new development work (e.g. making `think` configurable, or falling back to
prompt-embedded-schema extraction when `format` isn't honored), a separate
decision from verifying the caveat, and the `think: true` result above
suggests it would not be a simple fix regardless. `scripts/run_local_acceptance.py`
is retained as real, correctly-structured diagnostic infrastructure for a
future attempt (e.g. against a different model or a `loom_ollama.erl`
improvement), the same way `run_phi4_acceptance.py` remains despite its own
incomplete result.

## Live worker-to-planner clarification — September 15, 2026

Closes the "live clarification unverified" caveat on the "Blocking worker
questions routed to the planner" delivery row. 152+ deterministic tests already
covered the state machine; this is the first real run with live models on
both ends of the exchange.

New [`run_clarification_acceptance.py`](../internal/testing.md#worker-to-planner-clarification-acceptance)
builds on a disposable repository whose objective states a retry policy
(single-region jobs: 3 attempts; cross-region: 5) and that the job in
question is single-region — deliberately answerable from the objective's own
text, since `loom_clarification`'s prompt correctly refuses to guess at an
actual judgment call and defers those to the operator instead. A real Claude
worker (`loom_adapter_claude`, MCP enabled) must ask a blocking question
addressed to the planner (`loom_ask_question`, `recipient: "planner"`) before
writing the file; a real Claude `question_planner` must answer it; a second,
automatically-scheduled execution must use that answer to finish the task.

Three consecutive real runs, `--approve-fixture --timeout 600`:

- **Run 1: passed** in 119s. Worker asked `"Given the repository retry policy
  — single-region jobs use 3 attempts, cross-region jobs use 5 — and the fact
  that this nightly sync job only syncs within a single region, which retry
  limit (3 or 5) should be recorded in retry_limit.txt?"`. Planner answered
  `"3"`, `resolved_by: "planner"` (not escalated to the operator). Task states:
  `running → waiting_for_context → running → reviewing → completed`. Merged
  commit verified directly: `retry_limit.txt` contains `3`, `CHANGELOG.md`
  states `Retry limit set to 3 per single-region policy.`, exactly two new
  commits (agent commit + merge), no other files touched. Evidence:
  `/tmp/loom-clarify-j7obj_pp`.
- **Run 2: failed**, and the failure was itself informative rather than a
  plumbing defect. The same idempotency key (`retry-limit-policy`) was asked
  and correctly re-answered `"3"` across three separate executions
  (`execution-10`, `execution-29`, `execution-46`) instead of the worker
  reading its own prior resolved answer via `loom_read_context` before
  re-asking — each re-ask was handled correctly by Loom (a fresh
  `context-*` record, answered identically both times), but it burned all
  three of the task's configured attempts. The worker's final attempt then
  tried `printf '3' > .../retry_limit.txt && xxd ...` as a **Bash** command
  to write the file — denied by the configured tool permissions (only
  `Bash(git *)` and `Bash(sh verify.sh)` are allowed; file writes must go
  through the granted Write/Edit tools, which Run 1's worker used
  successfully) — and the worker's own final summary claimed success anyway
  ("Both files committed... commit `ceb614c`") despite the denial, matching
  this project's own standing caution: "An agent's final text or zero exit
  status does not prove that it edited, verified, or committed the task."
  Retries exhausted; task escalated. This is a real, live-model behavior
  finding about clarification specifically — not a Loom defect — retained
  for its own value at `/tmp/loom-clarify-c53tc5qr`.
- **Run 3: passed** in similar time, planner this time answering with a full
  sentence (`"Yes. Write 3 to retry_limit.txt. ... No ambiguity remains."`)
  rather than a bare digit — confirming the fixture's answer-parsing
  (`\b(3|5)\b`) is robust to natural-language variation, not just the
  minimal-answer case Run 1 happened to produce. Merged commit verified
  directly, same as Run 1. Evidence: `/tmp/loom-clarify-k1ql64wb`.

2 of 3 real runs passed the full cycle (ask → real planner answer → resumed
execution → validation → review → supervised approval → merge); the third's
failure was fully characterized and is a live-model-quality finding, not an
unresolved plumbing question — matching this project's own standard that
"implemented" does not claim every failure case passes live acceptance. No
code changes were made in response; the two new fixture files
(`test/fixtures/clarification_repo/`, `test/fixtures/clarification_objective.md`)
and the runner script are the only additions.

## Phase 4 coordinator shutdown-signal stall root cause — September 15, 2026

The updated suite passed **303 tests, zero failures** across four
consecutive runs (11.0–11.4 seconds each). Default `xref` reported zero
undefined calls and 109 unused-export warnings, unchanged. `rebar3 escriptize`
and `rebar3 release` both succeeded.

This closes the last open Phase 4 item: a previously reverted fix attempt
for a directly-captured "5-second stall" in
`loom_acceptance_coordinator`/`loom_repair_coordinator`/`loom_question_coordinator`,
whose trigger was left unresolved pending real OTP-level (`dbg`/`sys`)
tracing rather than another guess (see the September 13 same-node restart
guard entry below).

**The original theory was wrong, disproven by primary source, not by
further guessing.** The theory held that these gen_servers `trap_exit` but
have no `handle_info` clause for an ordinary shutdown signal, so a
supervisor's `exit(Pid, shutdown)` would be silently ignored until the
supervisor's own 5-second `shutdown` timeout escalated to a brutal kill.
Reading `gen_server`'s own source (`stdlib-8.0/src/gen_server.erl`,
`decode_msg/6` and `terminate/8`) shows this is impossible: a `{'EXIT',
Parent, Reason}` message — where `Parent` is the process that started this
one, i.e. its supervisor — is intercepted by the framework *before*
`handle_info/2` is ever consulted, and `terminate/2` is called
unconditionally. This exactly matches the earlier debug evidence that
contradicted the original fix ("`terminate/2` reached with reason
`shutdown` for exactly the scenario the fix targeted, before the fix
existed") — that evidence was correct, and the theory built despite it was
not.

**The real mechanism**, found by asking what else inside `terminate/2`
could take five seconds rather than re-guessing at the signal-handling
layer: both `loom_acceptance_coordinator` and `loom_repair_coordinator`'s
`terminate/2` call `stop_job/1`, which — only when the coordinator holds a
live capacity lease (a `busy` job with a `capacity_ref`) at the moment of
termination — makes a best-effort `Capacity:cancel/1` and `Capacity:release/1`
call to `loom_capacity_manager`, already wrapped in `try ... catch _:_ ->
ok end` because failure was already expected to be harmless (the lease is
released anyway by `loom_capacity_manager`'s own owner-death monitor once
this process actually exits — see the September 13 capacity reconciliation
entry). But those calls used the *default* `gen_server:call/2` timeout of
5000ms. If `loom_capacity_manager` is slow or unresponsive at that exact
moment, the call blocks for the full 5 seconds before the `catch` silently
swallows the resulting timeout exit — invisible in a plain stop (nothing
waits synchronously on it) but directly stalling a synchronous
`gen_server:stop(ProjectSup, shutdown, N)` the way the original tests hit
it, matching the recorded ~5-second figure exactly.

Confirmed by direct reproduction, not by inference: started a real
`loom_capacity_manager`, called `sys:suspend/1` on it to make it
unresponsive without killing it, then called
`loom_acceptance_coordinator:terminate(shutdown, State)` directly (already
exported, called outside its gen_server) with a `State` holding a
`capacity_ref` — timed at **5001ms**, every run. The identical repro against
`loom_repair_coordinator:terminate/2` measured **5002ms**. Fixed by adding
bounded-timeout variants `loom_capacity_manager:cancel/2` and `release/2`
and using a 1000ms bound at both `stop_job/1` call sites; the same
reproduction then measured **1001ms** and **1002ms** respectively — safe to
bound this tightly precisely because the call was already best-effort, not
a correctness dependency. `loom_question_coordinator` does not share this
code path at all (its `stop_job/1` never touches capacity) and was never
actually affected, despite being grouped into the original theory by
association.

Verified with a new, dedicated regression test per affected coordinator
(`loom_acceptance_coordinator_tests`, `loom_repair_coordinator_tests`),
each suspending a real capacity manager and asserting `terminate/2`
completes well under 2 seconds. Each was confirmed to fail — by hanging
past EUnit's own default 5-second test timeout, landing exactly inside the
reverted `release/2` call — with its corresponding fix reverted, then
confirmed to pass again with the fix restored.

## Phase 4 loom_task_tests flake root cause — September 15, 2026

The updated suite passed **301 tests, zero failures** across ten consecutive
runs (9.1–9.4 seconds each). Default `xref` reported zero undefined calls
and 109 unused-export warnings, unchanged. `rebar3 escriptize` and
`rebar3 release` both succeeded. No production code changed — only
`loom_task_tests.erl`.

Root-caused the previously "not reproduced in isolation"
`loom_task_tests` flake ("an intermittent stale read of `loom_task` store
state immediately after a synchronous `mark_ready/1` call under full-suite
load") by reading `gen_statem`'s own source
(`stdlib-8.0/src/gen_statem.erl`, `loop_actions_reply/9` and
`loop_actions/9`/`10`) rather than guessing further: a `{call, From}`
clause's own `{reply, From, ok}` action is dispatched immediately via
`loop_actions_reply`, and only *after* the full actions list is processed
does `loop_actions` check whether to invoke the new state's `enter`
callback. So for `waiting_dependencies({call, From}, mark_ready, Data) ->
{next_state, ready, Data, [{reply, From, ok}]}`, the caller receives `ok`
*before* `ready(enter, ...)` runs `persist_and_log/2`. This is documented,
intentional `gen_statem` behavior (using `state_enter` in
`callback_mode/0`), not a defect in `loom_task.erl`'s own logic.

Checked whether this is a production concern before treating it as
test-only: every synchronous task-transition function
(`start_running/1`, `complete_running/2`, `validation_result/2,3`,
`review_result/2,3`, `cancel/1`, `apply_repair/3`) is called from
production (`loom_scheduler`, `loom_review_coordinator`,
`loom_validation`, `loom_project_coordinator`), but none of those call
sites immediately read `loom_store` afterward — production exclusively
reacts to the async `{task_status, ...}` message `notify_owner/2` sends
*after* persisting, which is correctly ordered. Only test code that reads
`loom_store` directly right after a synchronous call, bypassing
`get_task/1`, is exposed. `get_task/1` is itself already a safe
synchronization point: it's a second `gen_statem:call`, which the process
only dequeues after fully finishing the state transition triggered by the
first one (`enter` callback included) — every currently-passing test in
this module already relies on this indirectly, via the `status/1` helper.

Confirmed the diagnosis deterministically rather than trusting the reading
of the source alone: temporarily inserted `timer:sleep(50)` at the top of
`persist_and_log/2` to widen the race window, which reproduced both
`events_persisted_test` and `task_persisted_in_store_test`'s exact
documented failures (`task_ready` missing from event types;
`waiting_dependencies` instead of `ready`) on every run. Added a
`get_task/1` call as a synchronization barrier before each test's direct
store read; both tests then passed reliably five runs in a row with the
artificial 50ms delay still in place, before it was removed (confirmed via
`git diff` producing no changes to `loom_task.erl`).

## Phase 4 budget durability and a test-isolation defect — September 15, 2026

The updated suite passed **301 tests, zero failures** across seven of eight
consecutive runs (9.0–9.3 seconds each; the one exception was the
pre-existing, already-documented `loom_task_tests` flake, unrelated to this
change — see the [job-supervision entry](#phase-4-validationreview-job-supervision--september-13-2026)).
Default `xref` reported zero undefined calls and 109 unused-export warnings,
unchanged. `rebar3 escriptize` and `rebar3 release` both succeeded.

`loom_capacity_manager`'s `costs` map (spend reported against
`global_budget`/`project_budgets`) had no durable backing. It survives a
same-node project restart (it's a top-level service, outside every
project's `one_for_all` subtree), but a full node restart — the scenario
the Mnesia + boot-reconstruction work added support for — reset it to zero,
silently granting a resumed project a fresh budget. Fixed using a
`cost_ledger` store table that already existed, unused, for exactly this
purpose (added during the Mnesia backend work with a comment noting it was
"forward-looking"): `report_cost/2` now also appends a `#cost_ledger_entry{}`,
and `init/1` reconstructs `costs` by summing the ledger per project. The
budget limits themselves are static sysconfig, unaffected — only the spent
amount needed reconstructing.

Writing the regression test surfaced a real, pre-existing test-isolation
defect this change made visible rather than caused. `loom_store_ets`'s named
ETS tables are public and outlive the process that creates them, and
`init/0` only created a table if missing — never resetting one that already
existed. That was invisible to nearly every test in the suite (each uses its
own generated ids), but the new cost-ledger reconstruction is the first
thing to read a store table in full aggregate, so leftover cost entries from
an earlier, unrelated test bled into a later one's budget check
(`loom_acceptance_tests`, `loom_repair_tests`, and this change's own new
test all failed this way before the fix below). One prior test
(`loom_intake_tests`) had already independently hand-patched around this
exact defect with a manual `ets:delete_all_objects(intakes)` right after
`init()` — a symptom that should have been a fix.

Tracing it further found the deeper cause: several test fixtures
(`loom_acceptance_tests`, `loom_repair_tests`, `loom_acceptance_protocol_tests`,
`loom_question_coordinator_tests`, `loom_context_tests`, `loom_intake_tests`,
`loom_worker_mcp_tests`) called `loom_store:init()` without first pinning
`application:set_env(loom_store, backend, loom_store_ets)`, unlike every
other fixture in the suite. Since that env var is process-global, these
modules silently inherited whatever backend an earlier-run test module last
set — and `loom_store_mnesia`'s `init/0` is deliberately *non*-destructive
(durability is the entire point), so if an earlier Mnesia-backed test module
ran first in the same `rebar3 eunit` invocation, `cost_ledger` entries could
persist across completely unrelated test modules. Fixed two ways, both
needed: `loom_store_ets:init/0` now calls `ets:delete_all_objects/1` on an
already-existing table instead of a no-op (matching what every caller of
`init()` already assumed, and this backend's own documented "no durability,
no crash recovery" contract — `loom_store_mnesia`'s `init/0` is untouched,
since non-destructiveness is exactly what durability requires there); and
every fixture above now pins the ETS backend explicitly, closing the actual
root cause rather than only its current symptom. The now-redundant manual
`ets:delete_all_objects(intakes)` workaround was removed.

Verified with a deterministic test in `loom_capacity_manager_tests`: reports
a cost, restarts the manager against the same store (simulating a full node
restart — this service isn't part of any project's supervision tree, so
nothing else exercises restarting it), and confirms the reconstructed spend
still causes the configured budget to be enforced rather than reset. Run
against the code with the reconstruction reverted first and confirmed to
fail (the exact expected single failure), then confirmed to pass again with
the fix restored.

## Phase 4 merge-state restart reconciliation — September 14, 2026

The updated suite passed **300 tests, zero failures** across three consecutive
runs (6.2–6.3 seconds each). Default `xref` reported zero undefined calls and
109 unused-export warnings, unchanged from the prior entry. `rebar3 escriptize`
and `rebar3 release` both succeeded. (A separate run of ten rapid consecutive
full-suite invocations, done while chasing this session's own test-generated
`/tmp` growth, turned up an unrelated but real environmental issue — see the
note at the end of this entry.)

The Phase 4 checklist item "exercise crashes, exhausted budgets, pending/failed
approvals, and interrupted merges" turned out not to be a verification-only
sweep. Reading `loom_merge_coordinator.erl` and `loom_project_coordinator.erl`
closely before writing anything found two real, already-shipped bugs, both
rooted in the same cause: merge outcomes were tracked only in two gen_servers'
in-memory state, never reconstructed from the durable `merges` records
`persist_merge/5` already writes on every attempt.

**Bug 1**: `loom_merge_coordinator`'s restart bootstrap re-derived "candidates"
from every task currently `completed`, with no memory of which were already
merged. For a `trusted` project with the real `loom_merge_git` backend, this
meant a restart would re-attempt `git merge --no-ff` on an already-integrated
branch — git treats this as a safe no-op, but Loom still wrote a duplicate
`#merge{}` record and a duplicate `merge_completed` event. For a `supervised`
project it was worse: the operator would be asked to re-approve a merge that
already happened. Invisible in the existing suite because every test there
uses a fake, stateless `merge/2` backend with no notion of "already merged."

**Bug 2**: `loom_project_coordinator`'s `integrated` map (gating a dependent
task when `dependency_gate => integrated`) reset to `#{}` on every restart.
This isn't a rare opt-in: `loom_project_sup` sets `dependency_gate =>
integrated` automatically whenever `merge_enabled => true`, i.e. for
essentially every real project. The two bugs turned out to be entangled: Bug
1's erroneous re-merge cascade happened to call `mark_task_integrated/2`
again as a side effect, accidentally keeping dependents unstuck — so fixing
Bug 1 alone, without also fixing Bug 2, would have introduced a *new*, worse
regression (a permanently stuck dependent) for the default configuration of
any merge-enabled project. Both had to land together; this was caught during
design, before either was implemented, by reading `dependencies_satisfied/2`
and `loom_project_sup`'s `dependency_gate` derivation together rather than in
isolation.

Fixed by reconstructing both from stored `#merge{}` records:
`loom_merge_coordinator:reconcile_merge_state/2` groups a project's merge
records by task, and a task with any `completed` record is `merged` — full
stop, regardless of how many `failed` attempts preceded it; a task with
failed-only history and a resolvable task pid is reconstructed into `failed`
(so `retry/2` keeps working exactly as before); a completed task with no
merge record at all still becomes a fresh candidate, exactly as before this
change. `loom_project_coordinator:reconcile_integrated/1` seeds `integrated`
from every `completed` merge record for the project. A second, subtler issue
surfaced while writing the tests: a resumed task's own state-enter
notification can reach `loom_merge_coordinator` via its live subscription
(registered before the bootstrap snapshot is even read) independently of the
bootstrap resend, bypassing a filter placed only on that resend path. The fix
moved the guard into the persistent `{task_status, TaskId, completed}`
handler itself, the single place both paths funnel through — this is the
kind of bug a live-timing-dependent design can hide even from a test written
specifically to catch it, which is why each test below was confirmed to
actually fail before its corresponding fix landed, not just to pass after.

Verified in `loom_merge_coordinator_tests`, reusing its existing stateful
fake `merge/2` adapter, real project/task/store fixture, and `merges_for/1`
reader: a restart after a `trusted` project's only task is already merged
does not re-merge it (no second `merge/2` call, `merges_for/1` stays length
1, `merged` map reconstructed); a restart while a `supervised` project's
merge is still pending approval preserves that pending state (not
auto-merged) and approving it afterward still works; a restart after a merge
failed preserves the `failed` state (not auto-retried) and `retry/2` still
works afterward; and a restart with a root task already merged and its
dependent forced back to `waiting_dependencies` (simulating a crash landing
in the narrow window between a merge completing and its dependent noticing —
inherently unreproducible live, since both happen inside one synchronous
call chain) correctly unblocks the dependent without re-merging the root.
Each new test was run against the code with its corresponding fix reverted
first, confirmed to fail, then confirmed to pass again with the fix restored.

Budget/cost durability across a full restart remains open: `loom_capacity_manager`'s
`costs` map has no durable backing, so while it survives a same-node project
restart (it's a top-level service, not part of any project's supervision
tree), a full node restart resets it to zero, silently granting a resumed
project a fresh budget against its configured `project_budgets` limit. Found
during this same investigation; deferred as a separate root cause (a global
service, not per-project state) needing new store schema for cost accounting.

**Environmental note, unrelated to this change**: chasing test flakiness
during this work found roughly 1,500 leftover `/tmp/loom-*` directories
accumulated across this session's extensive `rebar3 eunit` usage. Several
fixtures (e.g. `loom_project_coordinator_tests:with_repo/1`) name their temp
directory with only `erlang:unique_integer([positive])`, which restarts from
a low, deterministic value on every fresh `rebar3 eunit` VM — so once any one
run leaves its directory behind, a later run reusing the same counter value
for the same fixture collides (`{error,eexist}` on worktree creation, or a
stale sibling table read in `loom_store_mnesia_tests`). Clearing `/tmp/loom-*`
made ten-rapid-runs-in-a-row consistently clean; this is plausibly the same
mechanism behind the previously-documented "intermittent stale read... not
reproduced in isolation" (`loom_task_tests`) entry, though that wasn't
directly confirmed. Not fixed here (no code in this change touches those
fixtures); worth a follow-up to give those temp paths a collision-resistant
suffix like `loom_merge_git_tests`/`loom_repo_manager` tests already use.

## Phase 4 objective-acceptance restart reconciliation — September 14, 2026

The updated suite passed **296 tests, zero failures** across four consecutive
runs (8.9–9.0 seconds each). Default `xref` reported zero undefined calls and
109 unused-export warnings, unchanged from the prior entry. `rebar3 escriptize`
and `rebar3 release` both succeeded.

The previous entry deliberately left acceptance-enabled projects on the older
halt-and-preserve path, reasoning that reconciling an in-flight assessment
round was "a materially different problem (an assessor job, not a task)."
Reading `loom_acceptance_coordinator.erl` and `loom_project_coordinator.erl`
closely before designing anything found the opposite: it needed **less** new
machinery than the task case, because an assessor is read-only right up
until its result is applied through a single, round-checked step
(`acceptance_result/3`). An interrupted round never mutated anything the
restart could leave in an uncertain state — the lost job's cost is wasted,
nothing else is unsafe. `loom_acceptance_coordinator:start_next/1`, already
the generic "is there a round to run" check called after every ordinary
status change (not restart-specific), redispatches a fresh assessor for any
project it finds `evaluating` with no changes of its own. The only change
needed was in `loom_project_coordinator:initialize_project/3`: delete the
acceptance-specific carve-out so every non-terminal project goes through the
same per-task `reconcile_project/1` the previous entry built, and stop
forcing the project's stored status to `active` there — leaving `evaluating`
and `escalated_for_human_review` alone is what lets the acceptance
coordinator's and operator-resolution paths recognize the resumed project at
all.

That same read turned up a real, already-shipped latent bug, not a
hypothetical: `#state.added_tasks` (repair-added tasks) and
`#state.acceptance_added` (acceptance-followup-added tasks) were plain
in-process counters hardcoded to `0` in `init/1`, never reconstructed from
anything durable. This was invisible before the previous entry, since any
restart discarded all task state; once a restart resumes a repair-enabled
project instead of halting it, a reset counter would silently grant a fresh
`max_added_tasks` budget on top of whatever was already spent — the exact
mechanism this feature depends on being correct. Both counters are fully
reconstructable from data already being stored (`added_tasks => [...]` on
each history entry that actually added tasks, in either a task's own
`repair_history` or the project's `acceptance.history`), so `init/1` now sums
that for every project, fresh or resumed alike — one code path, since a
fresh project's histories are empty and sum to `0` anyway.

Verified in layers: `loom_acceptance_tests` rewrites the restart test to
confirm a project interrupted mid-round-2 comes back `evaluating` at the same
round with history and tasks intact, and that the restarted coordinator
redispatches a fresh round-2 assessor which completes normally afterward
(previously this test asserted the opposite — that the project halted
`failed`/`interrupted` — which no longer happens by design); a second, new
test spends a project's entire `max_added_tasks` budget on a round-1
followup, restarts, and confirms round 2 is correctly refused for exceeding
the budget rather than being handed a fresh allowance. That second test was
run against the code with the counter-reconstruction fix removed to confirm
it actually fails without the fix (it does, on exactly that test) before
confirming it passes with the fix restored — evidence the test would have
caught the bug, not just that it currently passes.
`loom_wiring_tests` needed a
matching update: `api_interrupted_project_suppresses_stale_task_actions_test`
depended on the removed carve-out (it restarted a plain `active`
acceptance-enabled project — one that had not even started a round — and
expected the old blanket-halt behavior). It's replaced by two tests: one
confirming such a project now resumes normally with its task's available
actions intact, and one exercising the API's `reconciliation_required`
surfacing (`loom_api.erl`, unchanged) directly against a seeded interrupted
project record, since the fallback halt path it displays is no longer
reachable by simply restarting a healthy project.

No new end-to-end boot script was run for this entry: unlike per-task
reconciliation, which needed real git worktree evidence, this change adds no
new boot-specific code path — `loom_project_sup_sup:reconcile_from_store/1`
already calls the same `initialize_project/3` a same-node restart does, and
that boot path was already verified end-to-end in the restart-reconstruction
entry below. The deterministic same-node restart tests exercise the exact
code this entry changed.

## Phase 4 restart reconstruction — September 14, 2026

The updated suite passed **275 tests, zero failures** in 8.3 seconds. Default `xref`
reported zero undefined calls and the existing 110 unused-export warnings.
`rebar3 escriptize` and `rebar3 release` both succeeded.

Reading the code first, rather than assuming scope, found the actual gap
narrower than "reconstruct coordinators" suggests: the same-node restart guard
(previous entry) is keyed purely on "does this project already exist in the
store," and `project_options` is confirmed static, node-wide configuration
(`loom_sup.erl` reads it once from `application:get_env(loom, planner, #{})`,
shared by every project the singleton `loom_planner` creates) — so
reconstruction needed no new persistence, only something to call
`loom_project_sup_sup:start_project/3` for previously-known projects at boot.

New `loom_project_coordinator:needs_restart_reconciliation/1` decides which
stored projects need this: any non-terminal project, or a `failed` project
specifically left `interrupted` by an unresolved earlier restart (checked via
the exact reason atoms `initialize_project/3` produces) — not every `failed`
project, which would need a live process forever for no benefit; status and
history reads already work directly against the store without one, and
`with_project_child/3` (`loom_api.erl`, backing `resolve_acceptance`,
`resolve`, `cancel`, `approve`) is the only thing that actually needs a
supervised project. `loom_project_sup_sup:reconcile_from_store/1` applies this
per project, independently — a single project's `start_project/3` failure is
recorded as a `project_reconciliation_failed` event rather than aborting the
others or crashing boot. `loom_app:start/2` calls it once, synchronously,
after `loom_sup:start_link/0` returns (deliberately not from inside
`loom_sup:init/1`, where one project's failure would abort that supervisor's
whole all-or-nothing init).

Verified two ways: `loom_project_coordinator_tests` covers the predicate
exhaustively (every status × acceptance-reason combination), and
`loom_project_sup_sup_tests` covers `reconcile_from_store/1` against a real
`loom_sup` with pre-seeded store records. Beyond both, a throwaway end-to-end
script (not committed) drove the actual boot path: configured
`loom_store_mnesia` with a real on-disk directory, booted `loom` for real via
`application:ensure_all_started/1`, seeded an `active` project, stopped every
application including `mnesia` (confirming files remained on disk),
rebooted against the same directory, and confirmed the project reconstructed
as `failed`/`interrupted` with a live supervisor and a
`project_restart_interrupted` notification fired — the same observable
outcome a same-node one_for_all restart already produces, now reached from a
genuine full-process restart. One real bug surfaced and was fixed in the
script itself, not the shipped code: `application:set_env/3` on an
unloaded application gets silently reset when a later `ensure_all_started`
loads it from `.app.src` defaults — real deployments are unaffected since
`sys.config` is applied before any application loads.

This reaches the same safely-halted state a same-node restart already
produces; it does not resume in-flight work or inspect uncertain execution
outcomes, which remains open Phase 4 work.

## Phase 4 durable Mnesia backend — September 14, 2026

The updated suite passed **263 tests, zero failures** in 7.8 seconds. Default `xref`
reported zero undefined calls and the existing 110 unused-export warnings.
`rebar3 escriptize` and `rebar3 release` both succeeded; the packaged release's
`.rel` file confirms `mnesia` is included as `{mnesia, "4.26", load}` (code
loaded, not auto-started). A separate manual run booted against the packaged
release's own `_build/default/rel/loom/lib/*/ebin` (not the dev build), set
`loom_store_mnesia` as the backend, and confirmed a put/get round-trip —
evidence the release actually packages what the backend needs, not just that
`rebar3 eunit` can find `mnesia` on the general Erlang/OTP code path.

`loom_store_mnesia` implements the existing `loom_store_backend` contract
(`init/0`, `put/2`, `get/2`, `list/1`, `delete/2`, `append_event/1`,
`list_events/1`, `next_id/1`, `next_event_id/0`) with Mnesia `disc_copies`
tables, matching `loom_store_ets`'s one-record-type-per-table convention. It
is opt-in (`{loom_store, [{backend, loom_store_mnesia}]}`); `loom_store_ets`
remains the default, so no existing test or behavior changed.

Two Mnesia-specific correctness issues surfaced and were fixed before this
landed, not just theorized:

- **Table-name collision.** Mnesia backs each `disc_copies` table with an
  ETS table of the same name; the obvious choice of reusing the public table
  atoms (`projects`, `tasks`, …) collided with `loom_store_ets`'s own
  permanent, VM-lifetime `named_table` ETS tables of the same names —
  reproduced concretely as `{aborted, {system_limit, projects, {"Failed to
  create ets table", badarg}}}` the first time the full suite (not just the
  new module in isolation) exercised both backends in the same run. Fixed by
  namespacing the actual Mnesia table names (`loom_mnesia_<name>`) behind the
  same public logical names.
- **Volatile IDs.** `loom_store_ets:next_id/1` and `next_event_id/0` share a
  single `erlang:unique_integer/1` counter that resets every VM run. Harmless
  for an ephemeral store, but `next_event_id/0`'s value orders events
  (`list_events/1` sorts by it) and keys a `set` table — a reset counter
  would sort new events before old ones after a restart, and a reused
  integer would silently overwrite an old record. Fixed with a dedicated
  `disc_copies` counters table via `mnesia:dirty_update_counter/3` (a dirty
  op on a `disc_copies` table still writes through Mnesia's disk log, so it
  stays durable). New tests stop and restart the `mnesia` application
  against the same on-disk directory (standing in for a node restart without
  needing one) and assert: records and event order survive, and 20
  ids generated 10-before/10-after the restart contain no duplicates.

This makes the *data* durable. It does not make Loom's workflow restart-safe
by itself: nothing yet reconstructs `loom_project_sup` trees from stored
records at boot (durable or not, a full restart currently resupervises no
project at all), and live/uncertain executions are not reconciled. Both
remain open Phase 4 work, now unblocked rather than closed by this change.

## Phase 4 same-node restart guard — September 13, 2026

The updated suite passed **257 tests, zero failures** in 8.1 seconds. Default `xref`
reported zero undefined calls and the existing 110 unused-export warnings.
`rebar3 escriptize` and `rebar3 release` both succeeded.

`loom_project_coordinator:initialize_project/3` previously only checked the store
for an existing project record — the signal that this is a restart, not a fresh
submission — when `acceptance_planner` was configured; otherwise it unconditionally
treated a one_for_all restart identically to a brand-new submission, replaying the
original task list and discarding execution/validation/review progress made since.
The store check now runs unconditionally; a project found in a non-terminal status
stops as `failed` with an `interrupted` entry on its acceptance map (present on
every project regardless of objective acceptance) and no tasks recreated, the same
treatment acceptance-enabled projects already received, under a
`project_restart_interrupted` event and `project_restart_requires_reconciliation`
reason to keep it distinguishable from the acceptance-specific pair. New coverage
(`loom_project_coordinator_tests`) drives a non-acceptance project to a task
mid-run, kills a project sibling to trigger a live one_for_all restart, and asserts
the restarted project is `failed`/`interrupted` with zero task processes and the
pre-restart stored task record untouched. The existing acceptance-restart test
(`loom_acceptance_tests`) was re-run unmodified to confirm no regression.

This closes the narrower "replays instead of stopping" gap only. It is not durable
storage (state is still in-memory ETS, lost on a full node restart) and it does not
resume interrupted work — an interrupted project must still be inspected and
restarted manually. Both remain open Phase 4 items.

A related fix was attempted and reverted during this work: `loom_acceptance_coordinator`,
`loom_repair_coordinator`, and `loom_question_coordinator` trap exits with no
`handle_info` clause for an ordinary shutdown signal (documented in the entry
below). Adding one showed no measurable effect across 15 before/after
reproduction runs each way, and direct evidence from an earlier debug capture
(`terminate/2` reached with reason `shutdown` for exactly the scenario the fix
targeted, before the fix existed) contradicts the diagnosis. The originally
observed 5-second stall is real — captured directly, not inferred — but its
actual trigger is unresolved; the unverified change was not merged. Proper
`dbg`/`sys`-level tracing is needed before attempting this again.

## Phase 4 validation/review job supervision — September 13, 2026

The updated suite passed **256 tests, zero failures** in 7.4 seconds. Default `xref`
reported zero undefined calls and 110 unused-export warnings (110, not the prior
107: `loom_job`/`loom_job_sup` add a few unused convenience exports mirroring
`loom_worker`/`loom_worker_sup`'s own already-unused ones). `rebar3 escriptize` and
`rebar3 release` both succeeded.

New coverage verifies a supervised job (`loom_job_sup`) runs its function, is a
real, distinct child per job, and is killed when its supervisor is torn down
(`loom_job_sup_tests`). In `loom_scheduler` and `loom_review_coordinator`,
killing the coordinator while a validation/review job is in flight — simulating
the one_for_all restart a coordinator crash would trigger — now takes the job
down with it instead of leaving it to finish into a dead mailbox; the pre-existing
crash/cancel/completion tests, where no such restart happens, were re-run
unmodified to confirm no regression.

Repeated full-suite runs (14 total across this and the prior change) surfaced two
pre-existing issues unrelated to this change's logic, confirmed absent from it by
reproducing each independently:

- `loom_acceptance_coordinator`, `loom_repair_coordinator`, and
  `loom_question_coordinator` set `trap_exit` but have no `handle_info` clause for
  an ordinary `{'EXIT', Parent, shutdown}`, so an ordinary shutdown signal is a
  silent no-op for them; the supervisor only removes them via its 5-second
  brutal-kill escalation. This is invisible in a plain project stop (nothing
  waits on it) but became visible once tests here needed a live one_for_all
  restart plus a synchronous full stop — confirmed independently of any job_sup
  code path. The two new regression tests above avoid a synchronous stop after
  triggering a restart, matching the style `scheduler_kills_orphaned_validation_job_on_coordinator_crash_test`
  already used, so this does not affect their reliability.
- `loom_task_tests` (`events_persisted_test`, `task_persisted_in_store_test`)
  intermittently read stale store state immediately after a synchronous
  `loom_task:mark_ready/1` call, under full-suite load; reproduced on this branch
  at roughly 1 in 5–7 full runs, absent in 5/5 runs against the pre-change
  baseline in the same conditions, and never in isolation. `loom_task_tests`
  uses `loom_task` directly and shares no code path with this change; the
  suggestive but unconfirmed link is added scheduling load from this change's
  extra per-project supervisor and its two heavier, real-restart tests.

Neither is fixed here. Both are scoped to "Tie validation/review job lifetimes to
coordinator recovery" only by having been found while testing it, not by cause;
fixing them belongs with the shutdown-handling and durable-reconciliation work
respectively.

## Phase 4 capacity reconciliation — September 13, 2026

The updated suite passed **251 tests, zero failures** in 4.9 seconds. Default `xref`
reported zero undefined calls and the existing 107 unused-export warnings.
`rebar3 escriptize` and `rebar3 release` both succeeded. Logs are at
`<scratchpad>/loom-phase4-reconcile-{eunit,xref,escriptize,release}.log`.

New coverage verifies `loom_runtime_local` reports the process guard's own OS pid
before a command runs and that the pid is confirmed gone once the guard's cleanup
finishes. In the scheduler, a forced-death worker (guard pid reported "alive" by an
injected check) keeps its capacity slot reserved until the check reports it gone,
and a slot whose check never clears is released anyway once
`capacity_reconcile_timeout_ms` elapses, with a `capacity_reconcile_timeout` event
recorded. The existing crash/cancel/completion tests, where no guard pid is ever
reported, keep releasing capacity immediately and were re-run unmodified to confirm
no regression.

These are deterministic component tests using an injected liveness check, not a
real forced VM/process kill under load; that combination was exercised manually
(`SIGKILL` against a live packaged runtime) in the September 11 entry below, prior
to this scheduler-side change existing. Durable state and restart reconciliation,
and validation/review job ownership across coordinator crashes, remain open.

## Phase 4 local runtime — September 11, 2026

The updated suite passed **247 tests, zero failures** in 5.6 seconds. Compilation,
escript packaging, production release assembly, and packaged CLI help passed.
Default `xref` reported zero undefined calls and the existing 107 unused-export
warnings (exit 1). Runs used one allowed CPU, nice level 19, one Erlang scheduler,
and bounded deadlines.

New coverage verifies detached descendants are killed and reaped on command exit,
timeout, output overflow, and untrappable caller death. Worker supervisor shutdown
returns after OS cleanup. Tests also check exact output boundaries, explicit worker
failure on excess output, malformed UTF-8, invalid limits, preserved command exit
codes, bounded mailboxes with blocked logging, and timeout enforcement while the
callback is blocked.

The production release contains an executable, copied process guard and successfully
ran a command through its packaged runtime. A separate packaged-runtime BEAM process
was killed with `SIGKILL`; its detached shell and child disappeared from `/proc`
within the three-second check deadline. The PID marker is retained at
`/tmp/loom-runtime-vm-crash-ezdpfpo3/pids`. Suite, xref, and release logs are at
`/tmp/loom-phase4-final-{eunit,xref,release}.log`.

These are local Linux process guarantees. No live coding models were invoked.
Durable storage, restart reconciliation, and validation/review job ownership across
coordinator crashes remain open (capacity ordering during asynchronous forced-death
cleanup was closed in the entry above). The runtime does not bound Ollama HTTP
bodies or custom backends.

## Phase 3 completion — September 11, 2026

The final deterministic suite passed **235 tests, zero failures**. Compilation,
escript packaging, release assembly, and packaged CLI help passed. Default `xref`
reported no undefined calls; it exited 1 for 107 expected unused public/callback
export warnings. Deterministic runs used one allowed CPU, low priority,
`ERL_FLAGS='+S 1:1 +A 1'`, and bounded deadlines.

Acceptance coverage includes exact original criterion coverage, genuine evidence
references, integrated-target snapshots, bounded follow-up DAGs, separate supervised
approvals, repository changes, budgets, queue/deadline cancellation, stale results,
and round/task limits. Same-node project restarts retain evidence without replaying
work; completed/abandoned projects remain terminal. Killed capacity owners release
both queued and active requests. API, CLI, TUI, and notifications expose acceptance
status, reasons, reports, and valid actions. Shared-finding tests verify commit
identity, ancestry, unchanged trees, unmerged branches, missing objects, and bounded
verification failures.

The [Phase 3 live runner](../internal/testing.md#phase-3-feedback-acceptance) passed both scenarios
in **176 seconds**, using real Claude repair, coding, review, and read-only MCP
objective assessment:

| Scenario | Observed result |
| --- | --- |
| Recoverable validation failure | An injected `counter=2` commit failed normal validation. Claude inspected the failed revision, planned repair, committed `counter=1`, passed validation/review, waited for approval, and received objective acceptance after integration. |
| Completed graph with unmet criterion | The first task integrated `counter=1` but omitted the required changelog. Assessment marked criterion 2 unmet, created one follow-up, waited for its separate approval, and accepted the completed objective in round 2. |

Each fixture checked exact committed file contents and modes, clean worktrees,
validation/review records, task branch and candidate tree, target revision before
approval, integrated tree after approval, successful revision-matched MCP reads,
original objective preservation, and acceptance before completion notification.
The runner stopped its fixture processes and retained evidence at
`/tmp/loom-phase3-hjqb7y_t`, including the root `result.json`, separate scenario
repositories, raw model logs/results, packages, API snapshots, accumulated events,
and per-candidate approval records.

Initial graphs and the single bad commit are controlled fixture inputs. This pass
establishes live repair and objective acceptance under those conditions; it does not
establish live initial decomposition, intake/worker clarification, universal model
judgment quality, or durable recovery. At Phase 3 completion, persistence,
reconciliation, descendant termination, and output bounds remained Phase 4 work. The restart guard
stops uncertain work; it is not workflow recovery.

## Automatic repair and replanning — September 10, 2026

The deterministic suite passed **188 tests** after implementing opt-in repair
planning and follow-up DAG updates. The escript build and packaged CLI help also
passed. Checks used one CPU, `nice -n 19`, `ERL_FLAGS='+S 1:1 +A 1'`, and bounded
runner timeouts; no live coding agents or model inference were launched.

Fake planner, worker, reviewer, and merge adapters exercised automatic failure →
repair → follow-up execution → integration, plus separate supervised approvals.
Coverage includes execution/validation/review feedback, preserved contracts and
histories, graph validation, refusal to rewrite started consumers, task/project
limits, capacity queue cancellation, budget denial before and after queueing,
planner deadlines, late-result rejection, failed-worktree HEAD evidence, and
repository changes during planning. Adapter fixtures verify the repair schema and
Claude's disabled native/ambient tools.

This establishes deterministic orchestration behavior, not live repair judgment
quality. The protocol repairs the same task and inserts follow-ups; arbitrary
replacement and new prerequisites are outside its supported mutation shape.
At that checkpoint, independent objective acceptance, durable recovery, and general
process-descendant termination remained unfinished.

## Full coding workflow

On September 9, the disposable toy objective passed with Claude planning and review
and each of these coding workers:

| Worker | Result | Elapsed time |
| --- | --- | ---: |
| Claude Code | Pass | 71 seconds |
| Codex | Pass | 121 seconds |
| Antigravity CLI | Pass | 94 seconds |
| Mistral Vibe | Pass | 93 seconds |

The runner checked actual edits and commits, validation, independent review, the
supervised merge gate, an unchanged target before approval, final integration, and
completion notification. This was one toy task, not recovery or replanning acceptance.

Antigravity authentication had worked while headless Git and verification commands
were denied. The approved test temporarily added `command(git)` and
`command(sh verify.sh)` to its CLI policy. Both entries were removed afterward, and
the original settings were verified byte-for-byte. Worktree-first `--add-dir` and
clear native-tool instructions were also needed. No global permission change shipped.

## Local OpenCode tools

Later September 10 direct worker checks established a working native tool path:

| Model | Weights | Coding result | Time | Measured peak memory |
| --- | --- | --- | ---: | ---: |
| Qwen3.5 0.8B | Q8_0, about 1.0 GB | Pass | 137.79 seconds | 3.00 GiB |
| Qwen3.5 2B | Q4_K_M, about 1.9 GB | Pass | 211.43 seconds | 4.12 GiB |
| Phi-4 Mini | 3.8B Q4_K_M, about 2.5 GB | Native calls demonstrated; full coding failed | — | — |
| Qwen2.5-Coder 0.5B and 1.5B | Q4_K_M | Earlier read/coding profiles failed to produce usable native calls | — | — |

The passing Qwen checks independently inspected native command results, exact file
contents, successful verification, Git history, branch, and a clean worktree. They
did not run Loom planning, review, merge approval, or MCP. Measured memory covers
the test scope on that host; it is not a required or available-RAM claim for other PCs.

The Phi model was **Phi-4 Mini Instruct**, not full-size Phi-4. It reached OpenCode
and executed a real `cat counter.txt` round trip after configuration repair. Complete
coding attempts still produced malformed calls or incorrect/incomplete changes.
A constrained single-call array improved protocol compliance but did not establish
task correctness. The full-size Phi-4 model was not tested.

Early Qwen2.5-Coder failures were not demonstrated context overflow or memory pressure:
the requests remained below the configured limits and completed without OOM events.
A later Qwen3.5 4B load rejection was a model-admission/resource failure, not evidence
about its tool capability. The installed Qwen3 4B variant produced reasoning-only
output in the tested profile; the runner now rejects unsupported variants early.

Loom supports OpenCode through one configurable adapter. The diagnostic runner's
named profiles are not a model support list, and every model need not be retested to
add another provider/model selection to an existing OpenCode configuration.

## Confirmed defects and fixes

| Finding | Resolution and evidence |
| --- | --- |
| One-shot CLI processes waited on inherited stdin | Local runtime supplies EOF; contract tests cover execution behavior. |
| Inherited `PWD` could disagree with the worktree | Runtime sets absolute `PWD`; prompt and launch tests cover assigned paths. |
| Custom OpenCode model omitted requested temperature | Declare model capability `temperature: true` so numeric agent temperature reaches the wire; capture and negative control verified the difference. |
| Ollama 0.21.0 legacy Qwen template rendered tool definitions as Go structs | Private diagnostic profile uses `json .Function` and preserves mixed content/tool history; rendered-prompt capture verified JSON schema. Qwen3.5 retains its native renderer/parser. |
| Tested OpenCode 1.18.14 positional task handling altered quoted text | Diagnostic runner sends exact task text through stdin. |
| Native Bash kept exit status in metadata but omitted it from model feedback | Compact test plugin appends an exit-status marker; real OpenCode capture with a silent exit-7 command verified before/after feedback. |
| Headless fixture policy could deny required native Bash calls | Disposable fixture explicitly allows its native tool; no global permission relaxation. |
| Unicode task output could break terminal rendering | Unicode-safe rendering/truncation has regression coverage. |

The compact plugin and model-template repairs above belong to diagnostic scripts;
they are not silently installed into a user's OpenCode configuration by Loom.

An isolated Ollama 0.21.0 parser reproduction also found dropped later array calls
when tiny stream chunks contained brackets inside command strings, and failed
detection when prose preceded a bare tool array. A single-call profile avoids that
specific multiple-call case; it does not fix general model reliability or establish
an upstream parser repair.

## MCP communication

On September 10, 136 EUnit tests passed; escript/release packaging passed. Xref found
expected unused-export warnings, including callbacks, with no undefined calls.

| Check | Result | Time |
| --- | --- | ---: |
| Two actual stdio clients, operator CLI resolution, real OpenCode discovery | Pass | 3.72 seconds |
| Live Claude producer, blocking question, resumed producer, dependent consumer | Pass | 30.05 seconds |

The wire fixture exercised initialization, discovery, publication, resolution,
consumer reads, and rejection of a cross-project selector. OpenCode discovery used
`opencode mcp list` without model generation.

The live fixture verified a producer's finding and exact blocking question, enforced
`waiting_for_context`, released capacity, an operator answer, a new producer execution,
and a dependent consumer's read and acknowledgement. There were two completed
producer executions and one completed consumer execution.

Its task graph was supplied by the fixture. Review checked communication records
deterministically; native coding tools and merge were disabled. It did not prove
initial planning, independent code review quality, or live OpenCode model use of MCP.

## Repository-aware planning and OpenCode MCP

The new planning slice passed 144 deterministic tests, covering immutable reads,
path and file limits, scope separation, call/output budgets, expiry, owner death,
revocation, baseline changes, and adapter failure cleanup.

The live Claude fixture inspected the existing router, response helper, and tests
through scoped MCP calls. Its plan completed coding, validation, independent review,
verified supervised approval, merge, and notification in 110.75 seconds. Added
regression tests were also run against the original implementation and correctly
failed. This demonstrates repository-informed initial planning, not replanning or
objective-level completion evaluation.

OpenCode with Qwen3.5 0.8B made native MCP context-read and finding-publication calls.
New Loom audit records verified that it consumed the predecessor finding before
publishing the acknowledgement with the correct baseline revision. The bounded run
passed in 158.93 seconds at about 2.74 GiB peak cgroup memory. It used fixed execution
scopes, not a full OpenCode scheduling/merge workflow.

The operator reported overheating during the two-core local test. A memory ceiling
did not prevent sustained CPU heat. The test had finished by the time stop/cleanup
was checked; no further local inference was launched. These timings are historical
evidence, not a recommendation to repeat that CPU load.

## Worker-to-planner clarification: deterministic validation

The next slice adds opt-in blocking technical questions, one planner attempt per
question, per-project limits, operator deferral, and the existing bounded task
resumption path. Changed source modules and new regression cases compiled with
warnings treated as errors, using a single CPU and low priority. A broader strict
compile attempt encountered the existing `error/3` naming warning in
`loom_mcp_stdio`; it was not a test run.

Tests were initially paused following the overheating report. After the operator
authorized testing, commit `1d75a8b` passed all 152 deterministic tests on 2026-09-10:
26 focused tests in `loom_context_tests`, `loom_question_coordinator_tests`,
`loom_planner_adapter_claude_tests`, and `loom_wiring_tests`, followed by 126 tests
in the remaining 25 test modules. The two `rebar3 eunit --module=...` runs exited
successfully in 2.84 and 2.13 seconds including compilation and startup.

Both runs used one CPU through process affinity, nice level 19,
`ERL_FLAGS='+S 1:1 +A 1'`, and a 90-second deadline. The scheduler crash fixture's expected crash
report did not cause a test failure. Logs were retained in
`/tmp/loom-clarification-tests-z_5094f5.log` and
`/tmp/loom-remaining-tests-wad_5okr.log`.

The live clarification flow remains **unverified**. No live coding agents or local
model inference were launched. The earlier 144-test and live acceptance results
predate this slice.

## Initial objective clarification and resumption

The initial-intake slice passed all 167 deterministic EUnit tests on 2026-09-10.
The final full-suite run exited successfully in 2.89 seconds including compilation
and startup; EUnit reported 1.997 seconds. The rebuilt escript completed in 0.57
seconds, and its help output exposed the intake inspection, answer, and cancellation
commands. All commands used one CPU, nice level 19, and one Erlang scheduler.

Fixtures verify that no project or tasks exist before clarification, recorded
answers resume planning, duplicate answers cannot start a second project, stale
rounds and conflicting retries are rejected, and round/retention limits hold.
They also cover fresh repository context after an answer, cancellation, planner
restart, interrupted resumption, retention of a candidate project ID before startup,
and preservation of supervised merge approval. An initial test fixture omitted
required objective sections; correcting the fixture resolved those failures.

Final logs: `/tmp/loom-intake-final-suite-j2_80sln.log` and
`/tmp/loom-intake-final-cli-eif7lc6j.log`. No live agents or local inference were
launched. Live model clarification quality, durable recovery, and project replanning
remain outside this evidence.

## Cleanup and retained evidence

The recorded test nodes, bridges, workers, and temporary scopes were cleaned up.
Antigravity settings were restored; local model experiments used private profiles.
Regenerable dependency caches are removed after bounded local tests, since `/tmp`
may consume RAM through tmpfs. The Phase 4 runtime update below records the newer
descendant-cleanup coverage.

Runners retain `result.json`, logs, relevant snapshots/wire captures, and scratch
repositories in per-run temporary directories. Those paths are machine-local and
may disappear. Superseded reports and per-attempt descriptions remain in Git history;
this record retains the conclusions and evidence limits without relying on volatile
individual run paths.

## Embedded contracts and instance foundations — 2026-09-16

Validated the implementation worktree based on `8799e35`. The pre-change baseline
passed 303 tests. The final full `rebar3 eunit` run passed **314 tests, 0 failures**.
`rebar3 compile`, CLI escript packaging, `loom --help`, and release assembly passed;
the final artifacts were rebuilt with `rebar3 do escriptize, release`.
`rebar3 xref` exited 1 with 127 unused-export warnings (including new interfaces
awaiting production consumers); it reported no undefined calls.

New evidence covers strict native v1 envelopes, safe bounded payloads, malformed
lists, invalid/cyclic graphs, operation allowlists, a pinned canonical digest,
result identity/generation matching, output bounds and required mutation receipt
references. The shared non-coding graph is loaded from an Erlang term fixture.

Two explicit capacity processes use separate Mnesia handles with identical logical
project/task IDs. Tests verify scoped reads/deletes/lists/events, independent
counters and budgets, rejection of another manager's lease reference, cost recovery
after service and orderly Mnesia restart, preservation of legacy and host-owned
tables, unchanged backend configuration, and rejection of incompatible scoped
table layouts. Temporary scoped-test directories are cleaned up and host Mnesia
configuration is restored by the fixture.

These checks qualify the foundation only. The validators do not authorize or
execute work. Individual scoped Mnesia dirty operations are not an atomic workflow
commit. Full instance supervision, context/notification/coordinator migration,
workflow execution through the public facade, the Elixir SDK, dashboard, abrupt
VM-loss recovery and product integrations remain pending. No live agents were
launched.

Machine-local logs: `/tmp/loom-embedded-full-eunit.log`,
`/tmp/loom-embedded-packaging-final.log`, `/tmp/loom-embedded-help.log`,
`/tmp/loom-embedded-xref.log`. Contract details and next steps are recorded in
[native v1 contracts](design/embedded-contracts-v1.md) and the
[embedded backlog](design/embedded-implementation-plan.md).

## Supervised embedded instances — 2026-09-16

Validated the implementation worktree based on `aa119f8`. The final full EUnit
suite passed **319 tests, 0 failures** after a clean build. Compilation, CLI
escript packaging, `loom --help`, and release assembly passed. A fresh BEAM also
started and stopped the standalone `loom` application with its context, capacity
and project services present and an empty default store. `rebar3 xref` exited 1
with 170 unused-export warnings, including callbacks and interfaces invoked via
configured service references; it reported no undefined calls.

The new instance suite runs two independent supervisor trees with identical
project/task IDs. Deterministic workers prove separate capabilities, context
questions/answers, execution results, notifications, costs and cancellation.
It routes the existing coding MCP bridge to the issuing context process and
rejects a token from the other instance, invalid routes and stale process routes.
Killing one context service restarts its dependent tree while the other instance's
worker keeps running. Service references resolve replacement processes, costs
recover, and stopping an ephemeral instance removes its owned ETS tables without
affecting the other instance.

Mnesia fixtures reconstruct each instance's open projects independently, escalate
interrupted tasks/questions in the correct scope, recover recorded costs, and
retain histories/counters across instance and orderly Mnesia application restart.
Library startup preserves a sentinel in the existing standalone store. Two older
Git recovery fixtures were also corrected to avoid temporary directory collisions
between repeated EUnit VMs and to remove their own temporary repositories.

The dynamic project supervisor now belongs to `loom_core`. Store initialization
moved from library application startup to the standalone composition root. Core
library startup does not start a coding workflow instance. The existing standalone
APIs retain their default paths; the record-based instance project helpers are
internal extraction scaffolding, not the public structured workflow API.

Scope limits: the shared v1 draft/review/gate fixture does not yet execute through
the public facade; coding services still need profile extraction. SDK/dashboard
packages, tenant/actor authorization for the new facades, atomic transition/effect
transactions, multi-node fencing, abrupt VM-loss recovery and product integrations
remain pending. No live agents or paid providers were launched.

Machine-local evidence: `/tmp/loom-instance-final-eunit.log`,
`/tmp/loom-instance-packaging.log`, `/tmp/loom-instance-cli-help.log`,
`/tmp/loom-instance-xref.log`. See the [instance lifecycle](design/embedded-contracts-v1.md#implemented-instance-lifecycle)
and [embedded backlog](design/embedded-implementation-plan.md) for current scope.

## Structured workflow facades — September 16, 2026

Validated the implementation worktree based on `d89cd2d`. After `rebar3 clean`,
the full EUnit suite passed **330 tests, 0 failures**. CLI escript packaging,
`loom --help`, release assembly, and a fresh-BEAM standalone start/stop smoke check
passed. `rebar3 xref` exited 1 with **174 unused-export warnings** and no undefined
calls. Generic worker modules now compile under `loom_core`; their former source
locations under `loom_adapters` are removed.

Eleven new workflow tests execute the unchanged draft/review/gate fixture through
native `loom_control` and `loom_query` APIs. They cover successful host acceptance,
rejection, repeat command receipts, changed-key conflicts, ten concurrent duplicate
submissions, expected-revision and gate-policy binding checks, receipt rejection,
ordered paginated native events, and JSON-serializable snapshots. Embedded project
supervision contains only task/worker/job supervisors, coordinator and scheduler;
no repository, review, merge, planner, model CLI or TUI participates in the fixture.
The prior coding and standalone wiring regressions remain in the full suite.

Two instances and multiple runs reuse logical step IDs without sharing results.
Wrong scopes/instances cannot query another run. Cancelling one delayed worker
terminates it while another instance continues. Host authorization is explicit and
default-deny; tests revoke completion/read authority, reject unknown operations and
mismatched/oversized results, enforce capacity denial/deadlines, and suspend
unresolved outcomes. Aggregate dependency inputs/candidates above the native limit
fail without invoking another operation. Large projection values are omitted with
digests so status remains readable.

An instance service crash and an orderly Mnesia application restart preserve run
identity/history and suspend interrupted read-only work without replay. Gate
commands update the owner's task status before returning, closing the interval in
which a second command could observe a gate whose task had already completed.
Unfinished execution records become uncertain on recovery.

Limits: this is a fixed-graph, local read-only execution foundation. Individual
Mnesia writes do not yet atomically commit task state, workflow revision, events
and command receipts. Remote asynchronous effects, retries, host questions,
artifact retrieval, cost reservations, multi-node fencing and abrupt VM-loss
qualification remain pending. The Elixir SDK, engine-only consumer build and
LiveView dashboard are subsequent slices. No live model or paid service was used.

Machine-local logs: `/tmp/loom-workflows-full-tests.log`,
`/tmp/loom-workflows-escript.log`, `/tmp/loom-workflows-release.log`,
`/tmp/loom-workflows-xref.log`, `/tmp/loom-workflows-startup.log` and
`/tmp/loom-workflows-help.log`. Reproduction commands are in [Testing](../internal/testing.md);
fields and limits are in [native contracts](design/embedded-contracts-v1.md#implemented-native-apis).


## Elixir SDK and independent consumers — September 16, 2026

Validated the worktree based on `6aeb683`. The clean standalone Rebar suite passed
**330 tests, 0 failures**. The SDK passed **8 ExUnit tests**, and its two fresh
consumer builds each passed the host integration test. CLI packaging, `loom --help`,
release assembly and a fresh-BEAM standalone start/stop smoke check passed. Default
`xref` exited 1 with **175 unused-export warnings** and no undefined calls.

Store and core now have independent Mix projects using their existing Erlang source.
The SDK dependency closure contains only core/store and OTP/Elixir applications;
Mnesia is included by store metadata for loading/packaging before an instance starts
its disk schema. The root Rebar coding/runtime build remains intact. Generic log
notification modules moved to core, and three OTP 29 deprecation warnings in shared
core source were corrected. The canonical fixture now ships in SDK `priv`; the
existing Erlang fixture path is a symlink to those same contents.

SDK evidence covers builders matching the unchanged native fixture, direct native
Control/Query calls, local and Registry names, supervisor restart, cancellation,
scoped event delivery and cursor reconnect. Subscriptions recheck current authority,
send one unacknowledged page, reject acknowledgments from another process or cursor,
stop on subscriber death, and report denial/unavailability without terminating the
caller. Startup validation/authorization happens before linking a subscription.
Loading the SDK alone includes Mnesia without starting a schema or workflow instance.

`python3 scripts/check_embedded_package.py` created a local Git snapshot, then built
fresh path and exact-commit Git consumers with the C compiler disabled. The Git
consumer resolved the SDK via `subdir` and its native dependencies from that same
checkout. After removing the original source directory, it assembled a production
release from the fetched dependency. The release included Mnesia/core/store/SDK and
excluded `loom`, `loom_runtime`, `loom_adapters`, `loom_cli` and `loom_tui`.

The release booted twice against one Mnesia directory: first boot completed one
run in instance A and cancelled its counterpart in B; second boot retained the
first completed run and added another. Before starting the host on the second boot,
the fixture started Mnesia and wrote a sentinel into a host-owned disk table; the
sentinel survived SDK/instance startup and execution. Each run consumed scoped
native events through the SDK subscription. The temporary snapshot commit was
`5fd44262b9d24050e913339fe7ab865427cafa3c`; it is a local qualification artifact,
not a published SDK revision. No remote Git access, Hex registry or paid model was
used. Toolchain: Elixir 1.20.2 / Erlang/OTP 29 on Linux.

Remaining boundaries: no Hex publication, minimum-version CI matrix, dashboard,
remote effect protocol or customer release qualification. Existing coding helper
modules still reside in core during incremental extraction; the consumer neither
loads their runtime applications nor starts their coding services. Poll subscriptions
own no workflow scheduler/database and do not add atomic event/state commits.
Mnesia transition atomicity, crash-consistent receipts, multi-node fencing and
abrupt VM-loss/effect recovery remain later slices.

Machine-local logs: `/tmp/loom-sdk-tests.log`, `/tmp/loom-package-qualification.log`,
`/tmp/loom-sdk-full-eunit.log`, `/tmp/loom-sdk-packaging.log`, `/tmp/loom-sdk-xref.log`,
`/tmp/loom-sdk-startup.log` and `/tmp/loom-sdk-help.log`. See [Testing](../internal/testing.md#elixir-sdk-and-consumer-checks)
for reproduction and the [SDK guide](../../packages/loom_elixir/README.md) for use.


## PG-7 step 1 — 2026-09-24

Persistent preview database setup passed on source
`adc34df3f419cfdef5289e0f73590049baf763d999afc52b4d82018a60cdd6b0`.
`python3 scripts/check_preview_postgres.py` passed seven lifecycle/permission checks
and owned fixture cleanup; evidence is `/tmp/loom-pg7-step1-check.log`. The check
covers repeatable setup, runtime privileges, durability settings, retained data
through stop/start, credential-file rejection and container ownership/configuration
checks. Python compilation, Elixir formatting and whitespace checks passed.
The earlier assertions passed but scratch-directory cleanup hit PostgreSQL ownership;
the corrected cleanup passed in the complete rerun.

The fresh preview database is prepared on persistent NVMe storage with core schema 9
and dashboard host schema 1. Runtime/default changes, signing-key persistence and
preview replacement remain steps 2–4. See [the rollout checkpoint](pg7-fresh-rollout.md).


## PG-7 step 2 — 2026-09-24

PostgreSQL is now the dashboard default; normal startup uses a persistent approval
key file and optional password file, and automatic demo seeding is disabled. The
preview runtime launcher configures and preserves private key material, supplies
only runtime credential paths, and refuses lost or replaced authority. Existing
legacy fixtures now select Mnesia explicitly; seeded browser fixtures opt in.

The isolated runtime check passed seven checks and cleanup, including PostgreSQL
default selection, no Mnesia/no seeded workflows, identical signed receipts across
two fresh VMs, and failed startup on missing key/credentials/schema/database:
`/tmp/loom-pg7-step2-runtime.log`. Database launcher regression checks passed all
seven checks and cleanup in `/tmp/loom-pg7-step2-database.log`. The explicit legacy
host suite passed 135 tests with 5 normally excluded in
`/tmp/loom-pg7-step2-host-tests.log`. Compilation, formatting, architecture, Python
compilation and whitespace checks passed. The broader PG-6 matrix was not rerun.

The selected preview remains unchanged; step 3 verifies the prepared PostgreSQL
host before step 4 cutover. See [the rollout checkpoint](pg7-fresh-rollout.md).


## PG-7 step 3 — 2026-09-24

The prepared persistent PostgreSQL preview passed SDK, browser and controlled host
restart verification on port 4116. Evidence is
`/tmp/loom-pg7-step3-5pxqejg5/report.json`; source fingerprint is
`0e677d46c867cad3099d18edce3766d75d0224442cfe145561092679c9a5dc90`.
One deterministic workflow completed with its transactional effect, model report,
and signed approval. Exact command replay preserved all eight compared durable
tables, SDK evidence and downloaded report bytes across separate host VMs. Core
schema 9, host schema 1/checksum, runtime role and stopped Mnesia were verified.

Browser checks cover the live connection, completed run, model report/history,
report download, reload and mobile layout, with no JavaScript or HTTP errors.
The check exposed and fixed an existing favicon/404-rendering issue. Both temporary
hosts stopped cleanly. The selected Mnesia preview on 4115 and its manifest remain
unchanged; it still returns HTTP 200. Database data and the original smoke run
were retained throughout verifier development; no reset or replacement run was used.

Host regression suite: 135 passed, 5 excluded
(`/tmp/loom-pg7-step3-host-tests.log`). Formatting, Python/Node syntax, architecture
and whitespace checks passed. Step 4 cutover remains; see
[the rollout checkpoint](pg7-fresh-rollout.md) for exact identities and evidence.


## 2026-09-27 — UX-06 first slice: all-age attention inbox

Added the independent `/attention` route backed by `Loom.attention/3`. The native
query uses the existing status/scope index to discover unresolved approvals,
uncertain outcomes, recovery and cancellation cleanup across all creation ages.
Exact-target review, issue/run ages, readable-only counts, bounded keyset pages,
live resolution, scope revocation and Back to inbox context are covered. Existing
approval status URLs remain run filters. No database migration or new lifecycle
state machine. See [contract](design/dashboard-attention-inbox.md).

Validation:

- Native protocol and attempt-history EUnit: 13 passed.
- SDK regression suite: 55 passed, 2 skipped. Six new lifecycle tests also passed
  on isolated PostgreSQL, including old runs with fresh gates, replay/deduplication,
  unknown outcome → cleanup → recovery, exact retry target, scope/read/list
  authorization, cross-context cursors, stable pagination after resolution, query
  bounds, terminal-history exclusion and unknown legacy ages.
- Dashboard component/navigation suite: 96 passed.
- PostgreSQL host integration: 24 passed (inbox, navigation, timeline). Final inbox
  route/return-context check: 3 passed. The tests filter approval issues explicitly
  so pre-existing recovery records do not push fresh fixtures onto later pages.
- Chromium: exact issue navigation and return, workspace/filter retention, reload,
  reconnect, desktop/mobile layout without page overflow, and legacy status URLs.
  Repeated from a fresh VM with retained PostgreSQL records and seeding disabled;
  recovery issues remained readable. The cold-start readiness check excludes the
  explicitly ephemeral sandbox instance.
- Packaged CSS rebuilt; architecture boundary and `git diff --check` passed.
- Persistent preview service on port 4115 refreshed and checked read-only, including
  retained issues, review/return, filters and reload. No reset, seed or migration.

The generic unconfigured `rebar3 eunit` entrypoint was not a valid full-suite gate:
its PostgreSQL-dependent modules require their disposable fixture. Focused native
checks and the PostgreSQL-backed SDK/host gates above are the applicable results.
Disposable validation output: `/tmp/loom-ux06-validation` (credentials removed
at cleanup). Desktop/mobile inbox captures are retained there.

UX-06 remains in progress: capacity/budget active blocker identity and resolution
need durable engine contracts. Historical admission denials and ordinary queued
attempts are not classified as unresolved blockers. Cleanup coverage is the
recorded unresolved external cancellation, not independent resource-cleanup proof.


## 2026-09-27 — UX-06 complete: admission holds and resolution

The six-category all-age inbox is complete. Capacity and budget denials now have
an explicit durable lifecycle via immutable `admission_policy: :suspend`. The denied
attempt, exact hold identity/age and scheduler stop boundary commit before dispatch.
Legacy/default `:fail` behavior is unchanged. Current admission probes do not reserve
capacity or restart work. Explicit revision-bound resume rechecks current conditions
and then performs fresh atomic admission; guarded cancellation closes settled holds
without hiding unresolved parallel effects. The dashboard shows exact hold evidence,
current readiness, limit links, and existing authorized confirmation actions. Newly
launched interactive samples opt in. No graph/timeline layout change or migration.

Validation on the final implementation:

- Native protocol and attempt-history EUnit: **14 passed**. Strict admission-policy
  validation accepts only the declared enum; legacy definitions remain valid.
- Full SDK suite: **60 passed, 3 skipped** (including the PostgreSQL-only restart
  case, run separately below). Capacity/budget lifecycle cases check no dispatch,
  limit changes after review, denied resume without attempt consumption, replay,
  current authority, immutable workflow budgets, safe cancellation, scope/read
  isolation, pagination and unresolved parallel side effects.
- Isolated PostgreSQL SDK inbox/hold suites: **12 passed**, including instance
  restart preserving issue identity/age and explicit continuation after recovery.
- Dashboard suite: **97 passed**. Host attention integration: **6 passed**, covering
  exact targets, permission revocation at confirmation, capacity resume, budget
  cancellation, live resolution, scope changes, fail-closed query bounds, legacy
  URLs and interactive sample opt-in. Existing navigation/timeline checks: **21 passed**.
- Chromium desktop/mobile: inbox navigation, exact held attempts, limit links,
  readiness/action availability, preserved workspace/filter context, reload,
  reconnect, no document overflow and no browser errors. Cold VM repeated against
  the same PostgreSQL records with seeding disabled; IDs and recorded ages compared
  exactly before browsing. Reproducible via `scripts/dashboard_postgres_browser.py
  OUTPUT --attention-only`, then `--attention-only --cold-attention`, using the
  disposable PostgreSQL fixture environment. The fixture never touches the preview.
- Host compile with warnings as errors, architecture boundary and diff whitespace
  checks passed. Final browser output and screenshots are retained under
  `/tmp/loom-ux06-complete-validation`; disposable credentials removed at cleanup.
- Persistent preview service refreshed on **http://localhost:4115/loom** and checked
  read-only: retained inbox issues, review/return, filter and reload. No reset,
  seed or migration of the persistent preview database.

Boundaries: holds require explicit policy opt-in; ordinary worker queueing remains
queueing. Cleanup continues to mean recorded unresolved external cancellation, not
independent proof of resource cleanup. These boundaries are part of the completed
[UX-06 contract](design/dashboard-attention-inbox.md).

## 2026-09-27 — UX-07 first slice: result and decision reading

Output now opens the primary host-normalized result before raw recorded output,
with artifacts and explicit reported-check observations. Completion and acceptance
remain separate. Decisions explains target, policy and approve/reject consequences
before bound fingerprints. Attempt Usage exposes the existing original/effective
charge and correction count. The accounting contract audit and remaining bounded
contributor/receipt work are in
[the UX-07 design](design/dashboard-output-decisions-usage.md). UX-07 remains in progress.

Validation:

- Dashboard package: **102 passed**, including completed-but-failed checks, unknown
  and unavailable reports, partial/escaped previews, expired artifacts, fallback
  recorded output, decision scope, and corrected usage with an original verified zero.
- PostgreSQL host RunTabs and dashboard integration: **41 passed, 1 excluded**
  (retention-specific configuration). Exact candidate attempt navigation and fresh
  bookmarks preserve result visibility. Updated a renamed fingerprint expectation
  and the old stream count to include its seven explicit span observations.
- Focused Chromium check: **passed**, desktop/mobile, keyboard disclosures,
  disclosure state across refresh/tab changes, exact attempt/workspace links,
  reload/reconnect, scoped budget copy, no document overflow or browser errors.
  Reproduce using `scripts/dashboard_postgres_browser.py OUTPUT --evidence-only`
  against the disposable PostgreSQL fixture environment. No commands are dispatched
  by the focused check. Screenshots and logs: `/tmp/loom-ux07-validation`.
- A broader browser run stopped before the evidence screens at the pre-existing
  telemetry row-count expectation (18 expected, 20 rendered after the API additions).
  It is not counted as a passing full browser qualification; the focused evidence
  scenario above was run independently on fresh fixtures.
- Host compile with warnings as errors, asset build, architecture boundaries,
  JavaScript/Python syntax and diff whitespace checks passed.
- Persistent preview refreshed at **http://localhost:4115/loom**. Read-only retained
  Output, mobile and reload checks passed; no reset, seed or migration of preview data.

No engine/schema changes or new aggregate totals in this slice. Original/correction
receipt history and aggregate contributor drill-downs remain explicit UX-07 work.

## 2026-09-27 — UX-07 completion: accounting contributors and settlement evidence

UX-07 is complete. Cohort charges and workflow token totals now expose bounded
contributor pages linked to exact attempts. Pages bind the caller, query and data
snapshot and recheck access; changes invalidate stale rows without losing the
current aggregate. Attempt Usage exposes original/effective charges, durable
corrections and receipt-reference fingerprints. Hosts may supply authorized
accounting documents through the optional evidence callback. The example delivers
a redacted current accounting record, explicitly distinct from a provider invoice.
Runs Usage remains the creation-cohort surface. No schema migration was needed.

Validation:

- SDK suite: **64 passed, 4 skipped**. Isolated PostgreSQL contributor/measurement
  suites: **7 passed**, including the separately enabled restart case. Checks cover
  contributor sums, verified zero versus unknown usage, reservations, bounds,
  correction invalidation, scope/caller/filter binding, read revocation, concurrent
  cohort changes, immutable originals and private receipt exclusion. Restart
  preserves correction evidence, contributor identity and totals.
- Native protocol, query projection, measurement and budget-control regressions:
  **39 passed** against disposable PostgreSQL, including restart/restore.
- Dashboard package: **105 passed**. PostgreSQL host Usage, artifacts, run tabs
  and navigation: **25 passed** on a fresh fixture database.
- Focused Chromium evidence scenario: **passed**, desktop/mobile, contributor
  sums, exact attempt and return context, corrected verified zero, token contributors,
  redacted document download, disclosure persistence, reload/reconnect, keyboard
  and no overflow/browser errors. Reproduce with
  `scripts/dashboard_postgres_browser.py OUTPUT --evidence-only` in the disposable
  PostgreSQL environment. The fixture correction is synthetic; no paid provider runs.
- Full dashboard browser scenario: **passed**. The chained timeline lookup initially
  missed its fixture after new runs pushed it off the first list page. It now filters
  by fixture name; the independent timeline scenario **passed**, including graph
  selection, immediate row highlighting, expansion, wait/attempt inspection, zoom,
  reconnect and mobile keyboard focus. Legacy telemetry/activity assertions were
  updated to match the existing 20 API keys and 19 retained activity observations.
- Host compile with warnings as errors, asset build, architecture boundaries,
  format, JavaScript/Python syntax and diff whitespace checks passed. Logs and
  screenshots are retained under `/tmp/loom-ux07-complete-validation`. Native
  qualification uses only current application paths; an obsolete cached application
  initially shadowed the public API. Repeat-run fixture key collisions were cleared
  only in the owned disposable test database.
- Persistent preview refreshed at **http://localhost:4115/loom**. Retained Output,
  settlements, cohort contributors, mobile layout and reload passed read-only.
  No seed, reset or migration of the persistent preview database.

Receipt fingerprints identify host evidence; Loom does not infer invoice validity,
currency conversion or provider billing. Missing legacy correction metadata stays
unknown. These boundaries are part of the [completed UX-07 contract](design/dashboard-output-decisions-usage.md).

## 2026-09-27 — UX-08: sessions and related runs

UX-08 is complete. Host-declared session namespace/ID is durable, immutable and
separately authorized by `correlate_session`. Bounded native/SDK queries group only
currently readable runs in the exact instance/application/tenant/resource scope.
Sessions catalog/detail pages expose run counts, states and observation freshness;
run headers link to membership and preserve session/page return context through
tabs and reload. There is no inferred child membership or cross-run accounting.

Validation:

- Native protocol and compact projection suites: **22 passed**. Session-bearing
  records round-trip with summary parity using the existing native compact format;
  legacy positional p1/p2 formats remain supported. No schema migration or backfill.
- SDK suite: **70 passed, 5 skipped**. Isolated PostgreSQL session/child-run suites:
  **12 passed**, including the separately enabled restart case. Tests cover
  correlation authorization and replay, immutable membership, namespace and full
  scope/instance separation, catalog/member pagination, malformed/stale cursors,
  caller binding, bounds, read/list revocation and explicit child membership without
  duplicate counting. Restart preserves identity and unchanged cursor validity.
- Dashboard package: **108 passed**. PostgreSQL host session, navigation and run-tab
  integration: **21 passed**, including exact return context, copied bookmarks,
  stale-page recovery, read revocation and workspace selection reset.
- Focused Chromium session scenario: **passed**, desktop/mobile, keyboard links,
  both declared members, all five run tabs, return-to-session, reload/reconnect,
  local table scrolling, no document overflow, workspace isolation and invalid
  cursor recovery. Reproduce with `scripts/dashboard_postgres_browser.py OUTPUT
  --sessions-only` in the disposable PostgreSQL fixture environment.
- Full dashboard browser scenario and the chained timeline scenario: **passed**,
  including existing commands, receipts, graph/inspector layout, selection and
  expansion. Session checks dispatch no commands. Fresh demo fixtures explicitly
  link two synthetic runs under `demo.conversation / september-launch`; no paid
  provider calls. Desktop/mobile screenshots were visually inspected.
- Asset build, host compile with warnings as errors, architecture boundaries,
  Elixir formatting, script syntax and diff whitespace checks passed. Evidence
  is retained in `/tmp/loom-ux08-validation`; disposable database and credentials
  removed after qualification.
- Persistent preview refreshed at **http://localhost:4115/loom**. Sessions, mobile
  reload and retained run detail passed read-only. Existing records are ungrouped
  because they lack declarations; the empty state explains this. No preview seed,
  reset, schema migration or retroactive correlation was performed.

The all-age discovery query deliberately fails closed above 10,000 scoped runs; it
does not pretend a partial scan is a complete session catalog. External conversation
activity, shared session controls and billing aggregation are outside this contract.
See [the completed session design](design/dashboard-sessions.md).


## 2026-09-27 — UX-09 service resources

Completed the [service-resource contract](design/dashboard-service-resources.md)
and Workflows/Execution pages. Optional host catalogs carry explicit service
identity, registered definition/version metadata and exact sandbox-to-attempt
mappings. Native scope and per-resource authorization filter all rows; run links
require the exact full definition digest and current run authority. Stale, missing
or future sandbox/worker reports cannot establish current state or eligibility.

Execution owns Workers, Sandboxes and Capacity. Legacy Runs Execution/receipt
links redirect with scope and cohort intact. Reviewed capacity/outstanding/budget
state and passive receipts survive the relevant tab/filter journeys; scope changes
clear them. No duplicate capacity forms, deployment/sandbox mutation controls,
schema migrations or inferred resource mappings were added.

Validation:

- Native executor callback/observation tests: **6 passed**, including new current
  connectivity/eligibility fields and stale masking.
- SDK suite: **77 passed, 5 skipped** (existing opt-in tests). New resource tests
  also passed on disposable PostgreSQL: **7 passed**. Cases cover application,
  tenant, resource and instance isolation; exact definition/attempt links; denied
  rows/targets; clock skew and missing timestamps; malformed/oversized/duplicate
  reports; provider failure/timeout and authorization revocation during callback.
- Dashboard package: **108 passed**.
- PostgreSQL host regression: **105 passed, 1 excluded**, covering resource pages,
  navigation, Runs views, capacity/outstanding/budget review and receipts,
  attention and run tabs. Final explicit demo catalog names were rechecked with
  **3 resource tests passed**.
- Chromium focused resource suite passed desktop/mobile, keyboard disclosure
  persistence, verified links, synthetic stale/unknown sandbox observations,
  workspace isolation, reconnect and legacy receipts. Full dashboard and timeline
  suites passed with the existing control/evidence assertions on their owning
  routes. Resource styling was inspected in desktop and mobile screenshots.
- Asset build, architecture boundary check (**91 native modules / 16 product
  modules**) and whitespace checks passed.

All mutating browser/host fixtures used an owned disposable PostgreSQL project.
The persistent preview is refreshed separately without seeding, reset, migration,
retagging or synthetic sandbox reports. Production hosts must supply their own
cached resource observations; the read-only API does not collect Airlock state.
