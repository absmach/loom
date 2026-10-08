# Dashboard UX implementation plan

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

**Accepted:** 2026-09-26

**Status:** UX-01–09 complete. UX-09 adds authorized host service catalogs and canonical Workflows/Execution pages. UX-08 adds host-authorized sessions and scoped related-run navigation. UX-07 includes result/decision presentation, coherent accounting contributors and durable settlement/correction evidence. UX-05 covers retained engine timing, explicit model/tool spans, the documented CLI formats, and declared child-run navigation. UX-06 adds the all-age attention inbox, including durable capacity/budget holds and explicit resolution.

**October 4 concept delivery:** the accepted dashboard concept now supplies the visual shell, overview, page search, cross-run discovery, UTC cron and PostgreSQL host administration, including signed incoming webhooks and enforced member roles. Existing approval, recovery, usage and capacity contracts remain authoritative. See [Using the dashboard](../../dashboard.md) for current behavior.

**Design:** [Agentic dashboard organization](agentic-dashboard-organization.md)

**Evidence:** [Competitive review and local findings](dashboard-competitive-review-2026-09-26.md)

## Outcome and boundaries

Make Loom useful for three daily tasks: find and diagnose a failed run, review the
exact candidate requiring approval, and reconcile an action whose outcome is
unknown. Preserve the dark visual language, Phoenix LiveView, embedded deployment,
public SDK boundaries and existing authorization and command semantics.

Hatchet informs navigation and operational structure; Trigger.dev and Inngest
inform execution investigation, trace/inspector layout and discovery. Agent
observability references inform evidence and accounting. This plan adopts selected
patterns, not a promise of feature parity or a wholesale copy of a console.

This is the completed dashboard delivery and acceptance record. The [D-series roadmap](dashboard-roadmap.md)
and completed PostgreSQL qualifications remain historical completion records.
Do not reopen those milestones or require a full engine rewrite for layout work.
User documentation continues to describe shipped behavior; update it when each
slice lands, not when a target feature is merely designed.

## Accepted design decisions

- Runs is the default landing page, with **All runs | Metrics | Usage** and an
  **Execution** link to the standalone service page (UX-09).
  Status chips filter the list; they are not another navigation hierarchy.
- One run has **Execution | Logs | Output | Decisions | Usage**. Execution has
  Graph/Timeline above the selected-step inspector and Run history pair. Graph
  remains the default.
- Keep run identity, stored status, evidence-backed reason, freshness and permitted
  actions together in a compact header. Label creation time as Created. Display
  Started only when an actual execution-start timestamp exists.
- Preserve collection context, selected attempt and evidence bookmarks through
  drill-down, refresh, browser Back and direct links.
- Needs attention is the independent all-age, six-category unresolved-issue inbox
  delivered in UX-06, backed by a bounded, authorized query contract.
- Separate execution completion from evaluation quality. Separate reported tokens,
  estimated cost, settled charges, unknown usage and held reservations.
- Add Sessions, Workflows and service Execution only when backed by real identities
  and queries. Do not ship empty navigation, a generic Agents catalog, a dashboard
  copilot, visual workflow builder or custom analytics editor in this program.

## Delivery order

All nine slices are complete within their documented contracts and qualification
bounds. The sections below retain the delivery sequence and acceptance criteria;
later delivered changes supersede the explicitly marked earlier slice boundaries.

| Slice | Result | Depends on | Completion status |
| --- | --- | --- | --- |
| UX-01 | Compact Runs views and selective loading | Existing projections and controls | Complete; [validation](../validation.md#2026-09-26--ux-01-runs-views-and-selective-loading) |
| UX-02 | Persistent investigation context and truthful summaries | UX-01 route conventions | Complete; [validation](../validation.md#2026-09-26--ux-02-investigation-context-and-truthful-summaries) |
| UX-03 | Run tabs and full-width investigation | UX-02 selection/context model | Complete; [validation](../validation.md#2026-09-26--ux-03-run-tabs-and-split-investigation) |
| UX-04 | Better discovery and stable live updates | UX-01–03 | Complete; [validation](../validation.md#2026-09-26--ux-04-columns-saved-views-and-stable-runs) |
| UX-05 | Execution timeline with explicit timing coverage | UX-03; timing/identity audit | Complete: [timing contract](dashboard-timing-contract.md), paged attempts/waits, explicit model/tool spans, selected CLI mappings and [declared child runs](child-runs.md) |
| UX-06 | Actionable attention inbox | UX-02–03; unresolved-issue query | Complete: six categories, durable admission holds and explicit resolution |
| UX-07 | Deeper output, decisions and usage investigation | UX-03; evidence/aggregation audit | Complete: result/decision evidence, bounded contributors and settlement/correction drill-downs |
| UX-08 | Related runs and sessions | Trusted correlation query | Complete: trusted correlation, bounded queries and scoped navigation |
| UX-09 | Workflow registry and service execution resources | Service scope, registry and worker/Airlock contracts | Complete: bounded host observations, verified registry/run links and canonical Execution |

**Delivery sequence (completed):** UX-01–03 established Runs organization and
investigation before discovery, timing, the inbox and contract-backed resources.
No further UX milestone is scheduled in this plan. Shared-service deployment and
production Airlock collection remain separate integration work.

## UX-01 — Runs views and selective loading

**Historical slice boundary:** UX-01 introduced four collection tabs. UX-09
subsequently moved Execution to its canonical standalone page and retained a
scope-preserving Runs link and legacy URL/receipt redirects.

Move the table into the first viewport and stop querying every summary for every
list refresh. Keep existing controls reachable and their scope explicit.

1. Add the four collection tabs and a compact filter/count/freshness row. All runs
   shows the table and selected-run bulk controls. Empty states explain whether
   there are no runs or no matches, with an applicable next action.
2. Move historical summaries to Metrics, accounting and budget controls to Usage,
   and local capacity/outstanding controls, executor observations and diagnostics
   to Execution. Reuse existing components and public projections.
3. Split loading by active view. The default list must not request execution,
   usage, history, executor inventory or API telemetry merely for hidden panels.
   Fetch any minimal data genuinely needed by visible counts/actions explicitly.
4. Keep command/receipt state independent of presentation loaders. Fresh
   authorization and exact-target checks still occur on actions and refresh.
   Receipt resolution needed for a pending action may run while its panel is hidden.

Execution contains mixed scopes: selected-run operation-state/local-worker
occupancy and reservations; instance-wide limit administration; host-scoped executor
inventory; instance API telemetry since startup. Label each section. A cohort
filter must never appear to narrow the target of an instance-wide limit change.
Collapse administrative diagnostics by default without weakening access checks.

Use collection URL parameter `view=all|metrics|usage|execution`; omission means all.
Unknown values normalize to all. On initial entry without an explicit view,
existing `batch` receipt links select All runs, `budget` selects Usage, and
`capacity`/`outstanding` select Execution. An explicit tab selection wins; preserve
receipt identity while switching. Audit other existing bookmarks before moving
panels, including anchors that require client-side compatibility handling.

**Acceptance:** At 1440 × 900, the first five rows of a deterministic populated
fixture are visible without scrolling past summaries. Each tab has honest scope,
loading, error and empty states. Instrumented loader checks prove inactive views
are not eagerly queried. Existing controls and receipt links still work. At
390 px wide, navigation is usable and any wide table scrolls within its container.

## UX-02 — Context, timing and reasons

Preserve the user's investigation and correct misleading labels before introducing
additional visualizations.

- Define an explicit allowlist for collection context: workspace, view, date range,
  query, status, cursor and supported layout fields. Serialize return context with
  bounded `list_`-prefixed URL parameters on run detail; decode it only into local
  dashboard routes. Do not accept arbitrary return URLs or copy command parameters.
- Preserve current run bookmarks (`step`, `attempt`, decision/evidence selection
  and log/activity filters). Reset cursors and incompatible selections when their
  query or scope changes. Back to runs restores the original cohort and view.
- Use `tab=execution|logs|output|decisions|usage|history` for run detail. Omission
  defaults to Execution, except recognized evidence links may select their owning
  tab. Invalid values normalize safely. Keep collection `view` distinct from `tab`.
- A same-target tab switch preserves a pending confirmation and its command ID.
  Changing workspace, run or bound action target invalidates the confirmation;
  never silently retarget it. Revalidate revision and authority on submission.
- Replace Created-as-Started labels. Separate total elapsed time from measured
  execution/queue/wait durations. Preserve unknown values.
- Replace generic failure explanations with authoritative recorded reasons when
  present; otherwise say that the cause is unavailable and link to evidence.
  A failed run does not prove a particular operation failed.
- Label the current Needs attention filter as approvals only and show its time
  window until UX-06 replaces the discovery contract.

**Historical slice boundary:** UX-02 established normalized `tab` URL state and
same-target command retention through LiveView patches. UX-03 subsequently shipped
the five visible tabs, panel partitioning, keyboard traversal and full-width
inspection, keeping Run history beside the inspector. UX-04 added supported
column/layout context. The approvals-only discovery above was replaced by UX-06.

**Acceptance:** Opening a filtered/paged list row, changing detail tab state, reloading,
and returning restores the intended collection. Copied bookmarks resolve the same
attempt under current authorization. Stale cursors fail visibly or reset with an
explanation. Tests cover scope changes, stale confirmations, lost replies and
unchanged command identity through presentation-only navigation.

## UX-03 — Run tabs and full-width investigation

Put run identity and permitted actions in the same header. Move existing panels
into five run tabs with Run history beside the inspector without losing retained evidence or action capabilities.

| Destination | Initial content |
| --- | --- |
| Execution | Full-width horizontal graph above an inspector/history pair |
| Logs | Current bounded selected-attempt activity stream, filters, pause/follow and explicit scope |
| Output | Existing result/artifact/product inspection and evaluation comparison components |
| Decisions | Bound approval review, retained decisions and policy/evidence references |
| Usage | Existing run/attempt token, reporting, reservation and accounting evidence |
| Run history (Execution right pane) | Durable events and command receipts, with existing pagination |

Reuse the activity renderer; the inspector's Logs link opens the same selected
attempt in Logs. Do not create a second independently maintained stream or imply
a whole-run merged log query exists. Evaluation success remains distinct from
workflow completion. Missing evidence gets a specific empty state.

**User correction, 2026-09-26:** the initial split reduced useful inspection space
and was rejected. The follow-up full-width inspector/collapsed history was also
rejected. Restore the original full-width horizontal graph and its scale, then
split the area below into the selected step/attempt on the left and visible Run
history on the right. Keep normal page scrolling for the inspector. History has
no top-level tab; it stacks below the inspector at narrow widths.
At narrow widths show one pane at a time with an explicit return action and
restored focus. Keep graph pan/zoom, keyboard operation and selection stable.
Fetch bounded evidence on selection; live refresh must not reset the pane, selected
attempt, scroll position or paused activity state. Highlight unread updates.

**Acceptance:** At 1440 × 900, the horizontal graph uses the full content width
and the prior width-based scale. Below it, inspector and history are aligned side
by side in the original proportions. The inspector has no fixed-height scrollbar. The three primary tasks can be completed without
hunting through unrelated panels. Read-only and action-enabled hosts work; approval
bindings, artifact authorization, recovery receipts and stale-command handling
remain intact. Tabs and pane controls work by keyboard; 390 px layouts avoid page
horizontal overflow. Existing deep links select and reveal their intended evidence.

## UX-04 — Discovery and live-update behavior

Add configurable columns using host-approved metadata, compact status/reason
summaries, and saved filter/layout views. Keep run identity and status visible.
Only expose sort/search options the public query actually supports; label
projection bounds and display-only metadata.

Start with browser-local saved views and portable allowlisted URL configuration.
Namespace local preferences by host and authorized scope; never store payloads,
authority tokens or command/receipt parameters in saved views. Shared server-side
views require a later ownership/access contract. A preference grants no access.

Keep list position stable while the user reads. Show a new-results indicator and
an explicit refresh action when inserting rows would move the selection. Preserve
selection by run identity and visibly remove ineligible bulk targets.

**Acceptance:** A saved/copied view restores supported filters and layout without
cross-scope leakage. Live updates do not move the focused row or change an action's
target. Selection and bounded pagination remain correct as runs change state.

**Delivered scope:** columns use the public list summary; hosts may narrow the
catalog via `run_columns/1`. Saved views are explicit browser-local selections,
limited to ten names per host/instance/scope/actor namespace. Creation ranges remain
fixed and copied links omit page cursors. Polls update retained rows; missing rows
become placeholders without links/actions and the prior page boundary is held until
refresh. Aggregate counts continue to describe the current authorized cohort.
Column toggles and saved views remain optional; missing browser storage does not
prevent navigation or copying a view link. See the [user guide](../../dashboard.md#columns-saved-views-and-live-updates).

## UX-05 — Timeline and timing contract

**Delivered:** [timing coverage audit and retained paging contract](dashboard-timing-contract.md),
an opt-in recorded-attempt timeline, and public `Loom.attempts/4` discovery of all
retained attempts within explicit scan limits. Graph stays the default. Ordered
queue/execution endpoints drive bars; missing/reversed times remain unmeasured.
Pages contain 40 rows, share whole-history timing bounds, and retain exact inspector
selection and 1×–8× zoom. New retries or retention changes invalidate page membership
with an explicit refresh. Current status updates keep cursors valid. Event-history
truncation remains separate. The approved full-width upper panel and lower
inspector/history pair are retained.

Dependency and approval occurrences retain individual identities, entry/exit
boundaries and outcomes in the authoritative transition commit. Admission records
an explicit dependency-wait/attempt relationship once; retries do not inherit it.
Opt-in timing pages include each retained wait as an independent record, with
bounded retention, legacy coverage and stale-cursor handling. Step summaries
preserve intervals and gaps; expanding reveals waits and attempts. Retries and
repeated waits default open, with Expand all / Collapse all and local disclosure
state preserved through polling. The inspector selects exact wait occurrences;
off-page evidence remains unavailable. Root steps have no dependency wait.
The [explicit span contract](attempt-spans.md) now retains up to 64 model/tool
snapshots per attempt through the owning worker's redacted activity callback.
`Loom.Span` records IDs, explicit parents, producer endpoints and outcomes;
`Loom.spans/6` reads them with fresh scope/read authorization. The selected attempt
can disclose nested calls and exact span evidence. Missing ends stay unknown,
including after attempt completion. The synthetic sample covers overlapping tools
and an unfinished model span without provider calls. Selected [CLI mappings](provider-spans.md)
now record Codex/Claude tool lifecycles,
optional Claude model messages and complete OpenCode tool snapshots. Observed
intervals are distinct from producer timestamps.

[Declared child runs](child-runs.md) now bind a new submission to an exact running
parent step/attempt and optional retained span. The child and parent index commit
atomically. The selected attempt shows child links with current authorized status;
each child header restores the exact parent evidence. Links survive restart,
retain workspace/list context, and do not imply nested timing, automatic joins,
cancellation propagation or cost rollups. The synthetic sample covers nested and
failed children. Graph remains the default.

**Completion boundary:** UX-05 is complete for the documented engine and reporting
contracts. Unknown CLI formats, live qualification of additional provider versions,
remote/post-execution span ingestion, cross-instance child links, recursive joins
and cost aggregation are separate extensions. Unsupported evidence stays explicit;
no guessed spans or historical backfill is presented as complete instrumentation.

The [coverage audit](dashboard-timing-contract.md) records operation/attempt timestamps,
queue and wait boundaries, event identity, causality, clock source, retention and
pagination. Arbitrary log lines are not paired into spans; reported model-event
counts are not treated as unique model calls.

`execution_view=graph|timeline` preserves the approved Graph default. Missing
durations and truncated history remain visible. Both views share the same
operation/attempt inspector and preserve exact evidence selection.

Model/tool spans and child-run links require explicit producer identity and parent
relationships. Show unavailable instrumentation as not reported. Preserve the
boundary between observed activity and authoritative execution state.

**Acceptance:** Fixtures cover retries, concurrency, waits, uncertain effects,
missing timing and truncated history. No invented duration or causal order;
selection, zoom and paging remain bounded on long histories. Any required public
contract changes land with SDK/engine validation before their UI depends on them.

## UX-06 — Needs attention as an inbox

**Complete:** independent `/attention` route; native/SDK bounded,
authorized all-age discovery; approval, unknown-outcome, recovery, cleanup, capacity
and budget issues; stable identities, issue/run ages, type counts, keyset pages, live resolution,
and links to exact existing review targets. No database migration. Legacy approval
status URLs retain their original run-filter meaning. See the
[issue contract](dashboard-attention-inbox.md) for identity, resolution, authority,
ordering, bounds and freshness.

**Admission lifecycle:** opt-in `admission_policy: :suspend` durably holds denied
operations before dispatch. Current-limit probes, explicit authorized resume, guarded
cancellation and restart persistence are implemented. Default terminal denial remains
compatible. Historical admission failures and ordinary queue waits are not active blockers.


The native bounded unresolved-issue query defines identity, resolution,
deduplication, age, authorization, pagination and freshness for all six categories.
Default discovery includes unresolved issues of any run creation age through the
existing store index. LiveView does not scan history. Issue age is separate from run age. Action availability still comes from current
contracts, not the inbox classification. Old status-filter URLs remain valid run
filters and are not silently reinterpreted as the new inbox.

**Acceptance:** An old run with a fresh unresolved issue is discoverable. Resolved
issues disappear correctly; one issue is not duplicated by repeated events.
Unauthorized records and counts never leak. Recovery and approval actions preserve
exact evidence and command bindings. The UI owns no second workflow state machine.

## UX-07 — Output, decisions and accounting depth

**Complete:** Output opens the primary artifact preview, distinguishes execution
from host-reported checks and keeps recorded output accessible. Decisions explains
target, policy and consequences before fingerprints. Cohort accounting and workflow
token totals have bounded, snapshot-bound contributor pages with exact-attempt
links. Attempt Usage exposes original/effective charges, durable correction history
and receipt-reference fingerprints; hosts can supply authorized receipt/accounting
documents through the optional evidence callback. Corrections, scope changes and
read revocation invalidate stale contributor pages. PostgreSQL restart preserves
the evidence. See the [completed contract and scope decisions](dashboard-output-decisions-usage.md).

Runs Usage remains the creation-cohort accounting surface. A separate billing or
receipt-time ledger is outside UX-07; the example host labels its redacted current
accounting record explicitly and does not manufacture provider invoices.


Improve the components reorganized in UX-03: put the resulting artifact and its
verification evidence first; explain decision target, consequence and policy;
link reported/estimated/settled usage to contributing attempts and receipts.
Audit aggregate coverage and correction semantics before adding new totals.

Keep unknown evidence, reservations, estimates and settlement separate. Model-call
latency and workflow duration need different measures. Do not double-count parent
and child reports, mix currencies or infer accepted quality from a completed run.
Use host-normalized evidence and existing product extension contracts.

**Acceptance:** Missing/partial reports, corrected usage, rejected candidates,
completed-but-failed evaluations and unresolved charges remain understandable.
Every total declares its scope, basis and coverage and supports a bounded drill-down.
Promote standalone Usage only when its cross-run query is ready; retain Runs Usage
as a cohort view backed by the same components and accounting semantics.

## UX-08 — Sessions and related runs

**Complete.** Host-authorized immutable session
membership, bounded authorized catalog/member queries, scoped session pages and
run-header links are implemented. Run navigation preserves session/page context;
current read permissions determine every row and count. No inferred cost/duration
rollup or child membership. Existing runs remain ungrouped; no schema migration or
backfill. See the [session contract and design](dashboard-sessions.md).

## UX-09 — Service resources

UX-09 delivers service application/environment identity, a read-only workflow/version
registry, worker liveness and capabilities, and Airlock resource mappings. Show
Workers, Sandboxes and Capacity only with real authorized observations. Distinguish
connectivity, placement eligibility, admission limits and observed cleanup.

**Acceptance:** Cross-application and cross-tenant isolation is exercised; stale
observations are explicit; registry versions link to actual runs. When standalone
Execution becomes canonical, replace the temporary Runs Execution surface with a
scope-preserving link. Do not maintain duplicate independent control surfaces.
Schedules remains a distinct resource, with its existing occurrence semantics.

**Delivered:** Optional native/SDK service-resource provider with explicit service
identity, read-only version metadata and exact-definition run links, and sandbox
to readable-attempt mappings. Worker reports now separate connectivity and
operation eligibility. Stale/unknown resource evidence is explicit. Workflows and
Execution have standalone routes; legacy Runs Execution and receipt bookmarks
preserve scope, cohort and passive receipt behavior. Capacity controls have one
owning surface; reviewed commands remain independent of tab/filter changes.

The [service-resource contract](dashboard-service-resources.md) documents bounds,
permissions and host integration. Production Airlock collection remains the host's
responsibility; no probe, sandbox provisioning or cleanup control is implied.
The demo registers explicit templates and has no sandbox mappings by default.
See [UX-09 validation](../validation.md#2026-09-27--ux-09-service-resources).


## Code boundaries and verification

| Area | Existing implementation touchpoints |
| --- | --- |
| Loading, routing, selection and receipts | `packages/loom_dashboard/lib/loom/dashboard/live.ex`, `router.ex`, `query_options.ex` |
| Layout and graph/inspector | `components.ex`, `graph.ex` in the same directory |
| Reused evidence/control components | `approvals.ex`, `actions.ex`, `token_usage.ex`, `model_activity.ex`, `inspection.ex`, `evaluation_comparison.ex`, `bulk.ex`, `capacity.ex`, `outstanding_capacity.ex`, `budget.ex` |
| Styling and browser behavior | `packages/loom_dashboard/assets/dashboard.css`, `assets/hooks.js`; packaged output under `priv/static/v1` |
| Deterministic host and integration tests | `examples/dashboard_host`; package tests under `packages/loom_dashboard/test` |
| Browser/release checks | `scripts/check_dashboard_browser.cjs`, `scripts/check_postgres_dashboard.py`; instructions in [Testing](../../internal/testing.md) |

Extract view-specific loaders/components when it makes state ownership clearer;
do not combine the first slice with a wholesale LiveView rewrite. Keep dashboard
queries on public SDK contracts. New indexing, spans or resources require their
own contract and implementation changes, not private database reads from the UI.

For each implementation slice:

1. Run the affected package tests and host tests for the changed boundary. Prioritize
   navigation/cohort tests for UX-01–02 and evidence/actions/approval tests for UX-03.
   Add behavioral checks for changed contracts, not tests that mirror markup.
2. Build assets with `npm run build` in `packages/loom_dashboard` when source assets
   change, and inspect both source and packaged asset diffs.
3. Exercise affected browser journeys on a disposable migrated PostgreSQL fixture
   host. Update existing tests to navigate the owning tabs instead of removing
   assertions for panels that moved. Do not run mutating fixture scripts against
   persistent user previews or use paid provider runs for layout acceptance.
4. Check desktop/mobile layout, keyboard focus, direct links, reconnect and live
   updates. Capture before/after images with fixture names and viewport dimensions.
5. At the first milestone, run the dashboard host gate described in Testing, including
   affected authorization and receipt regressions. Broaden engine/storage/release
   qualification only if that boundary changes or a concrete failure warrants it.

Record commands, fixture identity, outcomes and remaining limits in the
[validation history](../validation.md) when work lands. A passing screenshot does
not establish authority, accounting or recovery correctness.

## Completion record and plan maintenance

**UX-01 is complete:** collection view state, selective loaders, compact Runs
layout and existing panels behind tabs are implemented. Receipt-only bookmarks
select the owning view; explicit selections win. Hidden drafts/commands/receipts
retain authority checks. Browser checks cover the first five rows at 1440 × 900
and all four views at 390 px. The repository audit found no existing documented
fragment-only panel links requiring a client compatibility hook.

**UX-02 is complete:** bounded `list_` context survives evidence navigation and
reload; explicit `tab` state is normalized independently of collection `view`.
Same-target presentation patches retain the exact reviewed/prepared command;
changed targets clear it. Invalid evidence identities fail visibly. Created/elapsed
labels and attempt queue/execution timing distinguish available measurements.
Failure summaries use a retained stop event from the last 50 workflow events or
explicitly say the cause is unavailable; they do not infer an operation failure.

**UX-03 is complete:** five visible run tabs, a compact identity/action header,
full-width horizontal graph above the inspector/history pair, mobile navigation with focus restoration,
and exact-attempt links to Logs/Output/Usage. Mounted panels retain disclosures,
graph transforms and activity scroll. Known legacy evidence fragments select
the owning view; workflow revision and paused activity updates have separate
indicators. Detail queries remain bounded and reuse the existing SDK reads; this
slice does not add selective loading for detail tabs or a whole-run log stream.
The initial candidate passed the milestone host gate. User review then corrected
the layout and History placement; see the [correction validation](../validation.md#2026-09-26--ux-03-correction-graph-above-inspector-and-history).

**UX-04 is complete:** optional public summary columns with a host allowlist,
browser-local named views and portable filter/layout links, stable All-runs row
positions, explicit refresh for changed membership, and visible pruning of changed
unconfirmed bulk targets. The new-results indicator uses the existing Refresh
button to retain list density. Saved configurations exclude receipts, page cursors,
commands and authority; detail/back links still retain the originating page.
The approved UX-03 graph and inspector/history layout is unchanged.

The **UX-05** timing audit, optional timeline and retained-attempt paging contract
are implemented, including explicit instrumented model/tool spans for a selected
attempt. Selected CLI mappings are implemented with offline format/native-worker tests.
Declared child-run submission and navigation are also complete. UX-06 is complete; broader provider formats and orchestration extensions remain
outside the supported UX-05 profile. See [completion validation](../validation.md#2026-09-27--ux-05-completion-declared-child-runs-and-integrated-checks).
Arbitrary custom metadata, shared team views and additional sorting need public
contracts; UX-04 does not invent these or require an engine/service migration.

On completion of each slice, update its status and link the implementation and
validation evidence. Amend this plan if an audit changes a dependency; do not mark
a contract-dependent feature complete merely because its tab or empty state exists.

**Validation:** See [UX-01](../validation.md#2026-09-26--ux-01-runs-views-and-selective-loading)
[UX-02](../validation.md#2026-09-26--ux-02-investigation-context-and-truthful-summaries),
and [UX-03](../validation.md#2026-09-26--ux-03-run-tabs-and-split-investigation).
UX-06–09 are complete as described above. See [UX-09 validation](../validation.md#2026-09-27--ux-09-service-resources)
for the final resource/navigation slice. No further UX slice is scheduled here.
