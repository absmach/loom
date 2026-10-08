# Dashboard organization for agentic AI infrastructure

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

**Date:** 2026-09-25
**Status:** Design direction accepted on 2026-09-26; UX-01–09 complete as of 2026-09-27
**Related:** [Competition and product direction](agentic-infrastructure-competition.md),
[service architecture](loom-airlock-atomic.md), [dashboard roadmap](dashboard-roadmap.md)

**Accepted update, 2026-09-26:** This design incorporates the [expanded competitive review and local UI findings](dashboard-competitive-review-2026-09-26.md), including a dedicated Logs tab and explicit mixed scopes within Runs → Execution.

**Completion update, 2026-09-27:** The [dashboard implementation plan](dashboard-implementation-plan.md) records completed scope and acceptance. The historical baseline and initial navigation below describe the starting design; broader target ideas are not additional delivery commitments. UX-09 made Workflows and service Execution canonical, with Runs linking to Execution.

## Recommendation

Organize the dashboard around **runs, decisions and recovery**. Give developers a
searchable execution history, reviewers an actionable inbox, and operators a view
of capacity, sandbox health and usage. Keep the current dark visual language and
Phoenix/LiveView foundation. Change the information hierarchy before restyling it.

The primary experience should be:

1. Find a run or a problem requiring attention.
2. See what the agent did and why it stopped or is waiting.
3. Inspect the exact tool action, attempt, artifact, approval or receipt.
4. Take a permitted action and observe its durable outcome.

Hatchet, Trigger.dev and Inngest are the primary dashboard references. Hatchet
informs horizontal navigation, run investigation and worker operations; Oban Web
informs dense operational controls. The proposed layout below
is our design judgment, not a claim that any competitor lacks these capabilities.

## What the competition teaches us

Research used public documentation and published UI material on 2026-09-25,
including visual inspection of Inngest's published trace screenshot. No logged-in
customer account or usability benchmark was used.

| Reference | Documented pattern | Apply to Loom |
| --- | --- | --- |
| [Trigger.dev observability](https://trigger.dev/product/observability-and-monitoring) | Filter runs by status/name/environment; inspect live traces and logs | Put discovery and execution investigation at the center |
| [Trigger.dev run columns](https://trigger.dev/changelog/runs-columns) | Configurable table columns and shareable URL layouts; payload-derived columns are display-only | Let products surface useful domain identifiers without forking the table or implying unindexed filters |
| [Trigger.dev runs](https://trigger.dev/docs/runs) | Runs and attempts are distinct; replay creates a new run and can use newer code | Explain the identity, version and effect of every recovery action; do not copy an ambiguous Replay button |
| [Inngest traces](https://www.inngest.com/docs/platform/monitor/traces) | Resizable timeline and contextual details, with queue delays and retries | Use a split inspector, make time and attempt history legible |
| [Inngest sessions](https://www.inngest.com/docs/features/events-triggers/sessions) | Group related runs by a domain identifier; the search index can lag | Connect conversations and product jobs without making the grouping a new execution authority |
| [Inngest AI overview](https://www.inngest.com/docs/platform/monitor/ai-overview) | Usage, estimated cost and latency drill down to contributing runs; estimates have coverage limits | Make aggregates navigable and label accounting completeness and cost basis |
| [Oban Web](https://oban.pro/web) | Job inspection, queue controls, metrics and bulk actions | Keep frequent operational tasks compact and directly accessible |
| [Hatchet architecture](https://docs.hatchet.run/v1/architecture-and-guarantees) | Workers and engine are separate operational components | Separate workflow state from execution-host and sandbox health |

These products set expectations for operational usefulness. Our potential advantage
is connecting execution evidence to approvals, current authority and settled
business effects in the same investigation.

## Historical baseline — 2026-09-25

Before UX-01–09, the [router](../../../packages/loom_dashboard/lib/loom/dashboard/router.ex)
provided the run list, run detail and schedules. The
[navigation](../../../packages/loom_dashboard/lib/loom/dashboard/live.ex) included
Runs, Needs attention and optional Schedules. **Needs attention then meant
`waiting_for_approval` only**, not a general incident inbox.

Run detail was graph-first, followed by approval/usage panels and an attempt
inspector with activity, results and retained evidence. Capacity and usage had
bounded views; sessions and service-resource catalogs were not yet shipped.

UX-01–09 have since delivered run tabs and Graph/Timeline investigation, the
six-category attention inbox, evidence/accounting drill-downs, trusted sessions,
a read-only workflow/version registry and canonical Execution resource views.
Production resource observations remain host-supplied; workflow deployment and
sandbox provisioning are not dashboard capabilities. The
[user guide](../../dashboard.md) records current data and action limits.

The design below names target pages. Do not publish empty navigation items or
relocate current controls behind an unimplemented API.

## Scope and navigation

In service mode, keep **application and environment** visible in the top bar,
with an organization/workspace selector only where the authenticated host supports
it. For Atomic, the displayed scope must distinguish the Atomic application from
one of its customer workspaces. Do not silently treat tenant, application,
environment and Loom instance as the same identifier.

An authorized platform operator may select All applications. Product users see
only allowed scopes. Counts, search, suggestions and saved URLs obey the same
scope. A selector is navigation, not proof of authority. The embedded dashboard
keeps its host-provided scope mapping and hides irrelevant service selectors.

```text
Loom                        Application: Atomic     Environment: Production

WORK
  Runs                      Default landing page
  Needs attention           Approvals, uncertain outcomes, blocked work
  Sessions                  Related runs for a conversation or product job
  Usage                     Tokens, cost evidence, budgets and reservations

CONFIGURE
  Workflows                 Registered definitions, versions and capabilities
  Schedules                 Recurring submissions and occurrence history

OPERATE
  Execution                 Workers | Sandboxes | Capacity
  Settings                  Access, integrations, retention and audit access
```

This is the target navigation, introduced in stages. Ship Runs and Needs attention
first, retain Schedules, and initially organize existing summaries through the
[horizontal Runs tabs](#horizontal-navigation-within-runs). Promote Usage when its
standalone query contract is ready. Add Sessions, Workflows and Execution only with real authorized data.
Settings appears only for users with corresponding capabilities. Avoid a separate
Overview page until pilot users need a summary that Runs and the inbox cannot give.

Do not add an Agents sidebar merely because the product targets AI. Initially an
agent is an operation implementation or a label on runs. A persistent agent resource
needs defined identity, version and lifecycle semantics before receiving its own
management page. Likewise, keep logs, artifacts and evaluations attached to the run
that explains them; global catalogs can follow demonstrated search needs.

## Runs: the daily entry point

### Horizontal navigation within Runs

**Initial design, superseded in UX-09:** the four-tab layout below was delivered
in UX-01. Runs now has All runs, Metrics and Usage, plus a link to canonical
Execution carrying workspace and cohort context. Legacy Execution/receipt URLs
redirect there; capacity controls have one owning surface.

Use a second navigation level beneath the Runs heading to separate the content
currently stacked above the table. Start with **All runs, Metrics, Usage and
Execution**, with All runs selected by default. Keep this row distinct from the
navigation inside one run.

```text
Atomic / Production
Runs

[All runs]   [Metrics]   [Usage]   [Execution]
---------------------------------------------------------------
Created: last 24 hours   Status: All   Workflow: All   Search...
Matching runs: 128       Updated 3 seconds ago

Status       Workflow           Product reference      Created
Running      Generate app       Storefront             2 min ago
Suspended    Publish app        Admin portal           8 min ago
Completed    Verify candidate   Storefront             12 min ago
```

This is a proposed layout with illustrative values, not current instance data.

| Runs tab | Content | Scope and filter behavior |
| --- | --- | --- |
| All runs | Compact counts, filters, run table and selected-run bulk actions | Authorized matching runs; selected creation cohort |
| Metrics | Outcome counts, terminal durations and finish-time distributions | State each panel's time basis and coverage; do not treat a creation cohort as all finishes in that period |
| Usage | Existing cohort measurements and accounting/reservation summaries | Matching runs/attempts, with unknown evidence retained |
| Execution | Current local capacity, outstanding admission, executor observations and permitted controls | Mixed scope: operation-state/local-worker occupancy and reservations reflect the selected run cohort; limit administration is instance-wide; executor inventory is host-scoped; API telemetry is instance-wide since startup |

The horizontal menu separates views of work; status chips remain filters inside
All runs. Do not turn Running, Failed and Completed into extra navigation tabs.
Keep application/environment scope above the row. Put cohort filters under tabs
that use them. Execution separates selected-run observations from instance controls
and host observations, with a scope label and freshness on each section. Never
imply that a run filter narrows an instance-wide command. Instance API telemetry
belongs in a collapsed diagnostics area within
Execution, visible only with the existing administrative authority.

Opening an inactive tab must not eagerly load every other panel. Fetch only the
selected view's bounded data; preserve pending command/receipt state when switching.
Encode the selected tab in the URL alongside applicable filters and restore it on
Back. Existing links without a tab open All runs; links to an existing control or
receipt select the tab containing it. On small screens keep the tab row scrollable
and keyboard accessible, with the active tab clearly indicated.

This is the **initial embedded/current-data arrangement**. Keep Usage and Execution
out of the sidebar while these tabs are their only useful views. In service mode,
the standalone pages described above become the canonical homes for cross-run
usage and fleet management. Then retain Runs → Usage only as a filtered cohort
view with a clear link to broader usage, and replace Runs → Execution with a link
to the canonical Execution page carrying the authorized scope. Share components
and query contracts; never maintain two independent capacity-control surfaces.
The target sidebar is therefore a destination, not a reason to expose duplicate
entries during the transition.

### All runs table

Use a dense table with a compact health strip and stable filter bar. The question
is “what happened to this work?”, not “how many charts can fit on the page?”

| Element | Proposed contents |
| --- | --- |
| Scope bar | Application, environment, current authorization scope |
| Filter bar | Time basis/range, status, workflow, search, attention reason; model/worker filters only when indexed |
| Summary | Matching run count, active/waiting/failed counts, freshness and completeness |
| Default columns | Status, workflow/run name, product reference, current step or wait reason, created time, elapsed time |
| Optional columns | Workflow version, attempt count, agent/model labels, observed/estimated usage, worker and sandbox reference |
| Row action | Open run; contextual controls only when allowed by current state and authorization |

Keep run identity and status pinned. Host-approved metadata fields can supply
labels such as app name or ticket ID. Do not expose arbitrary sensitive payload
fields, or silently make display-only columns sortable/filterable. Search and
pagination remain bounded; truncated results need a visible boundary.

Preserve filters, selected view and table layout in shareable URLs. Preserve that
context when returning from run detail. An old run with a new problem must not be
hidden forever by the default creation-time range: the attention inbox uses
unresolved reasons, with its own explicit query semantics.

Current totals describe a creation cohort. Keep that label until a different query
exists. Do not present “runs created today” as “runs completed today.” An active-run
elapsed duration includes waits; queue time, execution time and approval wait time
should be distinct when evidence supports the split.

## Run detail: execution context beside evidence

Make an execution timeline/tree the default investigation view once the required
event model is available. Keep the current DAG as an equally accessible Graph
view for dependency questions. Do not delete the working graph before the timeline
can explain the same run reliably.

```text
Atomic / Production / Generate app / run-123              [Request cancellation]
Suspended · Outcome unknown · publish attempt 2          Updated 3 seconds ago
App: Storefront   Definition: v4   Policy: v2   Session: request-72

[Execution]  [Logs]  [Output]  [Decisions]  [Usage]

Horizontal workflow graph (full content width)
restore source → generate candidate → verify → approve → publish

Selected: publish / attempt 2             Run history
Status: outcome unknown · Reason: reply lost after submission
[Input] [Result] [Evidence] → Logs
Candidate digest, evaluation, receipt               [Inspect outcome]

History remains visible to the right of the selected-step inspector.
```

This is an illustrative wireframe, not real run data. The header shows the stored
workflow status and a separate attention reason; it does not invent a new engine
status. Action availability comes from current public contracts, not the drawing.

These tabs belong to **one selected run** and replace the Runs collection tab row
while it is open. Breadcrumbs and Back restore the collection view. Use five stable
run-detail tabs:

| Tab | Purpose |
| --- | --- |
| Execution | Timeline/tree or graph, with selected step/attempt inspector |
| Logs | Existing bounded activity/log stream for the selected attempt; show its scope and retention limits |
| Output | Final/candidate artifacts, structured results and relevant evaluations |
| Decisions | Pending approvals and retained decisions, exact bindings and actor history |
| Usage | Attempt/run measurements, reservations, budgets and cost evidence |


Execution retains the horizontal graph above a selected-step/history pair. Introduce the
Timeline/Graph switch only after timing and identity coverage are verified. Logs
reuses the current activity renderer and filters; an inspector link opens that tab
with the same attempt selected. A whole-run merged log stream needs a separate
bounded ordering/pagination contract and is not implied by the tab name.

The initial two-column layout was rejected in user review on 2026-09-26 because
it reduced useful inspection space. Subsequent review preferred the original
arrangement: a full-width horizontal graph, with the selected-step inspector below
on the left and visible run history on the right. Use normal page scrolling for
the inspector; event links lead directly to the right-hand history. Selecting a
step, attempt or observed tool call updates the inspector without navigation away
from the run. On narrow screens use a full-width inspector with an explicit Back
to execution action. Keyboard selection, focus restoration and non-color status
labels are required.

The timeline distinguishes logical operations, execution attempts, child runs,
model/tool observations, external waits and domain effects. Observed spans are not
authoritative workflow steps. If a producer reports no tool-level detail, show
“not reported”; never infer a tool history from arbitrary log text.

Retain event IDs and parent/attempt relationships. Remote clock timestamps alone
do not establish causal order. Keep long runs readable through collapsed groups,
paged history and bounded log tails; fetch detail on selection. Keep selected
run/step/attempt/tab in the URL. Do not force-scroll or replace the selection during
live updates; indicate new activity while someone is reading history.

Model messages and tool inputs/outputs are host-normalized evidence subject to
redaction and access policy. They are not a promise to expose model-internal
reasoning. Large artifacts remain references fetched through authorized access.

## Needs attention: a working inbox

UX-06 delivered the independent all-age inbox through the
[bounded attention query](dashboard-attention-inbox.md). It includes all six
categories below (capacity and budget are separate kinds). Legacy approval-status
URLs retain their run-list filter meaning; they are not the inbox.
Group items by what a person can do, with the age of the unresolved issue and a
plain-language explanation.

| Category | What the item must establish | Likely next action |
| --- | --- | --- |
| Approval needed | Exact proposal, artifact/evidence identity and current policy | Review, then approve or reject |
| Outcome unknown | Which external action lacks a settled receipt | Inspect/reconcile the original action |
| Recovery required | Failure reason and evidence that permits or forbids retry | Inspect, resume or retry the exact target |
| Capacity/budget blocked | Which limit blocks work and who can change it | Inspect capacity or request an authorized adjustment |
| Cleanup unconfirmed | Cancellation intent and last observed execution state | Inspect worker/sandbox cleanup |

“Recovery required” is not every historical failure. Define durable or derivable
resolution criteria; do not create a second workflow state machine in the UI.
Allow reason-based filters, and deduplicate multiple event reports for the same
unresolved issue. Do not invent assignment/acknowledgement semantics until there
is a persistent contract for them.

An approval review shows the proposed action and target first, then the candidate,
verification results, policy and consequences. The decision binds to the exact
evidence reviewed. Recheck authorization/revision on submission, preserve the
command ID on lost replies, and show the resulting receipt. A generic Approve all
button is inappropriate without an explicit bound review contract.

## Sessions, usage and execution

**Sessions** group runs for a conversation, customer request or product job. For
Atomic, one product request can link generation, verification and publication.
A session is not an Airlock sandbox session and is not a new scheduler. Namespace
its correlation key by trusted application/scope. Show related runs, attention
reasons and links; aggregate usage without counting parent and child evidence twice.
If an index lags, display its freshness and fetch authoritative state before actions.

**Usage** answers where resources were spent and whether further work can start.
Separate observed model tokens, estimated currency, settled charges, unresolved
usage and held reservations. Include time basis, provider/model, account/application
scope and evidence coverage. Link each aggregate back to contributing runs. Until
pricing and capture are reliable, label currency as an estimate or unavailable.
A model-call latency percentile and a whole-run percentile require different labels.
Do not sum incompatible currencies or units into a single total.

**Execution** is an operations page with Workers, Sandboxes and Capacity tabs.
Worker connectivity, leased attempts and eligible operations are distinct from
sandbox state and remaining quota. Show last observation time and unknown/stale
states. “Worker connected” does not mean “safe to run this operation.” Airlock
runner name alone does not prove isolation or egress enforcement. Surface verified
capabilities relevant to placement and the affected runs. Actions need explicit
scope: pausing admission does not cancel active work; requesting a sandbox stop
does not prove all external effects stopped.

**Workflows** is a catalog of registered definitions and versions, with compatible
operations, input schema, policy references and runs. Start read-only. Workflow
authoring remains code-based; this proposal does not require a visual builder.
**Schedules** stays separate because an occurrence and a workflow run are different
objects. Pausing a schedule affects future submissions, not already admitted work.

## Actions must describe their effect

| Label | Meaning |
| --- | --- |
| Inspect outcome | Obtain evidence about the existing action; no new execution |
| Resume | Continue an existing workflow when its recorded state permits it |
| Retry attempt | Execute an allowed replacement attempt under retained limits |
| Start new run | Submit new work with explicit input, version, budget and identity |
| Request cancellation | Record intent, then display observed stopping and reconciliation |
| Approve / Reject | Decide on the exact current proposal and evidence bindings |

Do not collapse these into a single Replay button. Do not infer stopped execution
from a successful HTTP cancellation response. When an action is unavailable,
explain whether the reason is state, missing evidence, capability or permission
without disclosing data outside the user's scope.

The dashboard must always use the same public control/query contracts as API
clients. Embedded and service deployments share components and semantics; neither
adds a dashboard-owned scheduler, billing ledger or provider parser.

## Implementation sequence and prerequisites

The [dashboard implementation plan](dashboard-implementation-plan.md) records
completed UX-01–09 delivery, code boundaries, dependencies and acceptance checks.
UX-01–03 established Runs organization, navigation integrity and full-width run
detail; UX-04–09 delivered discovery, timing, the attention inbox, evidence/accounting,
sessions and service resources.

Production integrations supply real identities and authorized observations through
those contracts. Broader service architecture and target navigation ideas outside
the completed plan remain separate work, not unfinished UX milestones.

Validate three primary tasks: diagnose a failed run, approve the correct candidate,
and reconcile a lost effect reply. Preserve the existing supported dashboard
profile; this design does not reopen D1–D6 or require another full storage
qualification. Success means finding the affected run, identifying its exact
attempt and reason, inspecting evidence, and taking the permitted next action
without losing context or mistaking an estimate for fact.
