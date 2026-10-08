# Dashboard competitive review and Loom improvement priorities

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

**Date:** 2026-09-26

**Status:** Research complete; direction accepted on 2026-09-26. See the implementation plan for delivery status.

**Baseline source:** Loom `6523dde`

**Related:** [Dashboard organization](agentic-dashboard-organization.md), [competitive landscape](agentic-infrastructure-competition.md)

**Delivery:** The [accepted design](agentic-dashboard-organization.md) consolidates the decisions; the [implementation plan](dashboard-implementation-plan.md) owns delivery order and acceptance. Findings below remain a dated research record.

## Recommendation

Keep Loom's dark visual language and Phoenix/LiveView implementation. Prioritize
finding work, explaining its state, and inspecting evidence without losing context.
Use Hatchet as a primary UX reference alongside Trigger.dev and Inngest. Broaden
our references to agent observability and recovery tools, rather than copying one
vendor's sidebar.

The immediate gap is information hierarchy. The current Runs page puts several
screens of operational summaries before the table. The execution graph and its
inspector are vertically separated. Strong existing capabilities—attempt history,
approval bindings, artifact evidence, retained usage and reconciliation—need more
accessible presentation. This is not evidence of superiority over competitors.

The proposed order is:

1. Make Runs a useful landing page and preserve investigation context.
2. Put execution structure and the selected item's evidence beside each other.
3. Build an actionable attention inbox with truthful explanations.
4. Improve agent evidence, usage attribution and related-run investigation.
5. Add service resources and advanced analytics as their contracts become available.

## Review method and limits

Reviewed the user's Inngest, Trigger.dev and Hatchet screenshots, current official
product pages, documentation and changelogs. Opened public pages in Chrome and
visually inspected published Inngest trace/AI overview images, LangSmith thread UI,
Langfuse trace UI, Oban job/queue UI, Kestra execution UI, and a frame of Restate's
published 1.7 UI video. Trigger.dev and Hatchet's detailed visual observations use
the user-supplied screenshots, supplemented by current official documentation;
their public marketing pages do not establish every current console interaction.
Temporal, DBOS and AgentCore were documentation comparisons, not authenticated
console tests. Several supplied screenshots contain 2024 dates; they are references,
not proof of the current cloud UI. For example, current Inngest documentation shows
a substantially different split trace inspector.

Read Loom's current components, LiveView routing/loading, activity renderer and
user guide. Inspected the already-running local preview profiles on ports 4113 and
4114 with Playwright/Chrome, at 1440 × 1000. Expanded the date range and opened an
existing run; no runs, approvals, schedules or settings were changed. Running
preview binaries were not rebuilt or verified to match HEAD; source findings are
separately confirmed against the checkout above. This is a UX review, not a runtime
qualification, accessibility audit, competitor performance test, or exhaustive
market survey. Edition and instrumentation requirements still apply.

Local review captures and the source-image manifest are in
`/tmp/loom-dashboard-review/` for this session. They are not repository assets.

## What each reference contributes

| Reference | Observed or documented pattern | Implication for Loom |
| --- | --- | --- |
| **Hatchet** | Supplied screens show grouped navigation, a run header with actions, Overview/Traces/Logs tabs, and trace bars distinguishing queue and execution time. Its official page documents contextual logs, input/output and OTel traces. [Source](https://hatchet.run/platform/observability) | Treat it as a primary reference for page organization and run investigation, as well as worker operations. Its horizontal detail tabs are not run-status filters. |
| **Trigger.dev** | Supplied screens show an expandable execution tree beside timing bars and a selected-item inspector. Current releases add configurable columns, URL-based layouts and an explicit banner for newly arrived runs. [Columns](https://trigger.dev/changelog/runs-columns), [live lists](https://trigger.dev/changelog/live-runs-page), [navigation updates](https://trigger.dev/changelog/dashboard-ui-updates) | Keep execution context visible, let users expose useful identifiers, and update status without moving the row they are reading. Smart columns are display-only in the cited feature; do not assume metadata filtering follows automatically. |
| **Inngest** | Current trace documentation and images show a resizable split, individual retry spans, distinct waits, queue/server timing and a timeline brush. [Traces](https://www.inngest.com/docs/platform/monitor/traces) | A split investigator and explicit timing are baseline expectations. A single undifferentiated duration does not explain a stalled agent. |
| **LangSmith** | Published thread UI shows turns, per-turn usage/latency and a switch between turn and trace views; documentation describes conversation grouping and thread feedback. [Published UI](https://www.langchain.com/blog/debugging-deep-agents-with-langsmith), [threads](https://docs.langchain.com/langsmith/threads) | Connect agent behavior to its conversation and result. Thread/session identity is a data contract, not just a new tab. |
| **Langfuse** | Published trace UI combines filters, a nested observation tree and selected input/output; sessions group traces, and usage can be ingested or inferred. [Trace UI](https://langfuse.com/docs/observability/overview), [sessions](https://langfuse.com/docs/observability/features/sessions), [cost](https://langfuse.com/docs/observability/features/token-and-cost-tracking) | Provide typed model/tool evidence and navigable usage attribution, with explicit provenance. Observation cost does not by itself establish Loom accounting settlement. |
| **Restate** | The 1.7 public UI video highlights in-flight/stuck work and service/deployment navigation. The 1.6 notes retain transient errors after recovery and describe distinct invocation controls. The separate vqueue screenshot is explicitly a prototype. [1.7](https://restate.dev/blog/announcing-restate-1-7), [1.6](https://restate.dev/blog/announcing-restate-1-6) | Show why progress stopped, retain earlier failures after eventual success, and make recovery choices understandable. Do not treat prototype controls as shipped UI evidence. |
| **Temporal** | Documentation describes saved visibility queries, multiple history views, relationships, workers and distinct cancellation/reset/termination actions. [Web UI](https://docs.temporal.io/web-ui) | Preserve investigation URLs, separate event history from execution structure, and state the consequences of actions. |
| **Oban Web** | Published job and queue images expose lifecycle, attempts, queue activity and limit controls together; its product page distinguishes features requiring Pro. [Web](https://oban.pro/web) | Keep operational controls compact and near their scope. Queue health and individual job state deserve separate views. |
| **Kestra** | Published execution screens separate Overview, Gantt, Logs, Input/Output and Metrics, while retaining a topology view. [Executions](https://kestra.io/docs/ui/executions) | Graph and timeline are complementary. Logs/output should be easy to reach. Do not import its force-state or workflow-authoring semantics into Loom. |
| **DBOS** | Console documentation distinguishes workflow lists, step/child-workflow traces, resume and fork-from-step; management requires Conductor for the cited profile. [Workflow management](https://docs.dbos.dev/production/workflow-management) | Distinguish definitions from runs, and replacement attempts from new executions. |
| **AgentCore / CloudWatch** | Documentation separates agents, sessions and traces, with trajectory/timeline inspection after observability is enabled. [Console guide](https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/view-observability-data-cloudwatch.html) | Keep agent/session/run/runtime concepts distinct and link them when authoritative identities exist. |

A further competitive development is query-driven analytics: Trigger.dev documents
SQL-style queries and editable dashboards; Inngest documents saved SQL queries over
runs, steps and spans, with historical indexing lag. This is useful later, but it
would not solve Loom's immediate navigation problem.
[Trigger.dev analytics](https://trigger.dev/changelog/query-and-dashboards),
[Inngest Insights](https://www.inngest.com/docs/platform/monitor/insights).

## Findings in Loom today

| Finding | Evidence | Consequence |
| --- | --- | --- |
| The run list is buried | In the two empty preview profiles, `#runs-table` begins at y=3,849.8 and y=4,099.1 CSS pixels. Full page heights are 4,263 and 4,512 pixels. `Components.runs/1` renders execution, usage, limit controls, telemetry, inventory and history first. | Several viewport heights of scrolling before the primary task is available—even with no runs. |
| The inspector is separated from execution | In one existing failed-run preview, `#step-inspector` begins at y=908; page height is 2,473. The graph sits above approval/usage and the inspector/history grid. | Selecting a step does not put its evidence beside the graph; investigation requires vertical movement. |
| List context is discarded | Run links pass only `workspace`; the All runs link likewise reconstructs the collection using only workspace. | Returning loses the search, status, date interval and page position. Browser Back alone is not an adequate substitute for coherent in-app navigation. |
| Attention is narrower than its label | Sidebar navigation maps it to `waiting_for_approval`; default dates still constrain the list. | Suspended/uncertain work is omitted, and old unresolved approvals may fall outside the window. |
| Creation is labeled as start | Both table and run header render `created_at_unix_ms` under Started. | The UI conflates submission/creation with actual execution start. |
| Status explanation is generic | `run_reason(:failed)` always says an operation failed. One inspected run shows completed operation nodes and a cancelled gate alongside that message. The underlying cause was not established by this review. | Explain a retained reason when available; otherwise say the cause is unavailable, rather than infer it from the status. |
| Navigation and query loading are coupled | `load_runs/2` always requests execution and usage projections, history, executor inventory and telemetry; index refresh also loads administration panels. | Tabs should avoid unnecessary queries, not merely hide already-rendered panels. No latency improvement is claimed without measurement. |
| Agent events are not full call traces | `ModelActivity.rows/1` groups bounded category/status/model reports and explicitly counts events, not unique calls. | Do not manufacture tool spans, exact call counts, conversations or call duration by pairing arbitrary log lines. |

Source anchors: [page composition and navigation](../../../packages/loom_dashboard/lib/loom/dashboard/live.ex),
[components and labels](../../../packages/loom_dashboard/lib/loom/dashboard/components.ex),
[structured activity](../../../packages/loom_dashboard/lib/loom/dashboard/model_activity.ex),
[current user guide](../../dashboard.md).

## Proposed navigation and page structure

Keep the current useful sidebar destinations first: Runs, Needs attention, and
Schedules where enabled. Group navigation more extensively as actual destinations
arrive. Keep application/environment visible in service mode; embedded hosts retain
their authorized workspace mapping. Existing workspaces are not automatically
applications, environments or tenants.

### Runs collection

```text
Workspace / Runs                               Live · updated just now
All runs | Metrics | Usage | Execution

Created: Last 24 hours  Status: All  Search…             Columns
Matching: 128   Running: 8   Waiting: 4   Failed: 3

Run / product reference   Status / reason   Version   Created   Elapsed
…
```

Values are illustrative. Keep filters and the first rows visible at 1440 × 900
without scrolling. Status chips are filters inside All runs. Mean durations and
large charts belong in Metrics. Show a new-runs banner instead of reordering the
list while someone reads it. Preserve fixed historical windows; if offering a live
relative window, label and implement it as a different time mode.

**Scope correction to the earlier proposal:** existing execution data has mixed
scopes. The operation-state/local-occupancy and reservation projections describe
the selected authorized creation cohort; administration limits are instance-wide;
executor inventory has its own host scope. Moving them to Execution does not make
them all host-wide. Initially show clearly separated “Selected runs” and “Instance
controls” sections, preserving relevant cohort filters. A future fleet page needs
its own query contract. See [execution observability](execution-observability.md).

### Individual run

```text
Runs / Generate report           Suspended · publication outcome unknown
Created …  Elapsed …  Definition …       Inspect outcome | More actions

Execution | Logs | Output | Decisions | Usage | History

Timeline / Graph                  Selected: Publish / attempt 2
Expandable steps + timing         Reason, timing, source and outcome
                                  Input | Result | Evidence
```

The proposed refinement to the earlier five-tab design is **a first-class Logs
tab**. Keep Execution as the landing tab with a compact summary header; a separate
Overview tab is unnecessary initially. Logs starts with the currently selected
attempt and an explicit selector. A searchable whole-run log stream requires a
bounded authorized cross-attempt query; it is not obtained by silently scanning
all histories. Timeline selection and log links preserve the exact attempt.

Start with Graph beside the inspector using existing data; add Timeline once its
data mapping is trustworthy. The default selection should explain the current
problem, with recorded causes preferred over generic status. Put the most useful
permitted action next to that reason. Previous failed attempts remain visible
when the latest one succeeds.

On narrow screens show execution or the inspector at full width with an explicit
back action. On desktop allow resizing, collapse nonessential navigation, and keep
selection during updates. Keep primary labels readable; use monospace for IDs,
timestamps and payloads rather than every label.

## Prioritized changes and dependencies

| Priority | Change | What exists / what is needed |
| --- | --- | --- |
| **P0** | Runs tabs and compact filter/summary/table layout | Reorganize existing components. Make optional projection loading depend on the selected tab; maintain authorization refresh and pending receipts independently. |
| **P0** | Persistent collection context and exact detail URLs | Existing URL parameters provide a foundation. Preserve allowed filters, range, cursor and selected tab through run/attempt links; validate return context rather than accepting arbitrary redirect URLs. |
| **P0** | Clearer run header, timestamp labels and state explanation | Rename creation timestamps now. Use existing retained reasons where available; audit reason projection coverage before adding richer summaries. Keep definition/policy versions already present. |
| **P0** | Split Graph/inspector and grouped evidence | Existing graph, attempt inspection, artifacts, approvals and usage can be rearranged without adding agent integrations. Place actions after the run identity in the visual hierarchy. |
| **P0** | Distinct empty, filtered-out, unavailable and disconnected states | Existing notices and host demo entry point are useful. Generic embedded UI needs host-provided setup links; do not hardcode a future service CLI or imply permission to submit. |
| **P1** | Searchable execution tree/timeline | Audit paged attempts, timestamps, retained events and expiry. Render known operation timing first. Add stable span/parent/call identity and clock semantics before nested model/tool timing. |
| **P1** | General Needs attention inbox | Need a bounded indexed unresolved-reason query, resolution criteria, age and direct target links. Old unresolved items must survive creation-range defaults. Deduplicate reasons without a UI-owned state machine. |
| **P1** | Better run discovery | Configurable existing columns and local saved views can begin with current fields. Workflow/model/worker/metadata filters and useful business-reference columns require explicit indexed projections or host-approved display fields, not per-row payload fetches. |
| **P1** | Decisions and results designed for review | Reuse exact candidate/evaluation bindings, artifact links, approval records and receipts. Show proposed action, target, validation and consequence before raw hashes/JSON. |
| **P1** | Useful Usage view | Reorganize current tokens, charges and reservations now. Model/workflow trends, expensive-run ranking and drill-down need matching aggregation/query contracts and accounting coverage. |
| **P2** | Sessions and related runs | Need trusted scoped correlation, parent/child relationships and aggregation rules. A product conversation is distinct from an Airlock execution session. |
| **P2** | Workflow/version catalog and execution fleet | Need registry, compatible operations, deployed code identity, worker liveness and Airlock sandbox mappings. Existing definition/policy versions are not a full deployment catalog. |
| **P2** | Saved shared queries, custom analytics and notifications | Separate product capabilities with persistence, indexing, retention and access controls. Do not infer them from dashboard layout or an existing bulk command API. |

## Agent-oriented improvements beyond layout

**Explain the action and its result.** Use readable step names and a brief
host-supplied purpose/target where available. Output should expose artifacts and
validation first. A technically completed run can have poor or unevaluated output;
show execution status and evaluation outcome separately. Unknown quality remains
unknown. Do not expose model-internal reasoning or imply it was captured.

**Make intervention coherent.** An inbox item should lead directly to the exact
attempt or approval. Approval review shows what will happen, to which target,
using which candidate, and which checks were recorded. After an action, show the
saved outcome and unresolved work. Keep Check outcome, Resume, Retry and Start new
run distinct. Retain existing reasons, revision checks and idempotent receipts.

**Make spending explainable.** Start with reported tokens, estimated money where
supported, settled charges and held reservations as separate values. Link an
aggregate to its contributing runs only when the query preserves the same scope
and time basis. Inngest's AI overview is a useful visual reference: model/function
breakdowns and click-through investigation, with explicit limitations on estimated
pricing. [AI overview](https://www.inngest.com/docs/platform/monitor/ai-overview).

**Support repeat investigation.** Add copy links/IDs, selected-attempt URLs,
previous/next navigation within a stable cohort, saved filters and keyboard
navigation. Keep live changes from stealing focus or scrolling a reader away.
Provide bounded log search, level filtering and context around the selected event.
These refinements matter as much as another chart.

## First delivery and acceptance checks

The first implementation should cover the four P0 structural changes plus empty
states, using existing contracts. It can ship before service mode, a fleet catalog,
full OTel ingestion or sessions. Retain the graph while timeline work proceeds.

Acceptance targets, not measured achievements:

- At 1440 × 900, All runs shows scope, tabs, filters and at least five fixture rows
  without page scrolling; empty states occupy the same useful area.
- Open a filtered/paged run, inspect an older attempt, reload, then return: range,
  filters, table state and selection are recoverable through valid URLs/Back.
- At 1440 × 900, the selected step and its inspector are visible together. At
  390 pixels wide, navigation and controls remain usable without page overflow.
- Failed, approval-waiting and uncertain-outcome fixtures expose the next useful
  inspection/action without searching through unrelated panels.
- Switching tabs preserves pending reviewed commands and receipt identity;
  reconnect or refresh does not replay them. Revocation still clears protected data.
- All runs does not fetch unselected metrics/usage/telemetry panels; selected-view
  query latency and payload size are measured against the baseline before claiming
  a performance improvement.
- Creation, start, finish, elapsed and queue/wait timing use documented meanings;
  unavailable values remain explicitly unknown.

Use focused component and browser checks for the affected navigation, selection,
authorization and command lifecycle. This research does not reopen D1–D6 or require
a new storage qualification. A later inbox/timeline slice needs its own contract
coverage and acceptance scenarios.

Defer visual workflow authoring, a global Agents catalog, a dashboard chat assistant,
a SQL editor, custom widget builders, global artifact catalogs and extra deployment
controls until an actual user need and supporting contracts justify them. The
near-term objective is that a user can find a run, understand why it needs attention,
inspect the evidence and take the appropriate action without losing context.
