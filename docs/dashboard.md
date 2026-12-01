# Using the dashboard

Loom Dashboard runs inside the application that owns your workflows. Your host
chooses which instances/scopes you can see and which actions are enabled. The
[runnable demo](getting-started.md) includes sample actions; another integration
may intentionally expose read-only views.

The built-in **User guide** opens an illustrated handbook in a separate tab.
**Help for this page** in the header opens the chapter for your current screen.
The guide supports search, direct chapter links and printing/saving as PDF. Its
[source](user/guide.md) is also readable in this repository.

## Start with Overview

**Overview** brings together recent runs, terminal success, p95 time to finish,
verified usage, a throughput chart and execution health. Each measurement states
its basis: creation cohort, finish-time window or current host observation.
**Open inbox** opens all unresolved issues, regardless of the run date range.

The sidebar groups activity, triggers, resources and workspace management.
Use **Ctrl/Cmd+K** or **Search pages** to jump to a page; arrows select a result,
Enter opens it and Escape closes search. The navigation becomes a drawer on small
screens. Theme, sidebar width and collapsed state remain local to your browser.

**Events** searches retained event metadata across readable runs and links to the
exact event in run history. **Scheduled runs** lists exact delayed retries with
state and not-before time. A due time does not guarantee execution. Refresh resets
an expired discovery cursor when the underlying evidence changes.

## Workspace administration

**Settings** has its own section menu: General, Appearance, Members & access,
Integrations, Execution & limits, Data & retention, and Change history. Sections
can be bookmarked with `settings_tab` while retaining the selected workspace.
Appearance changes the theme and desktop navigation style immediately in this
browser. These preferences persist when browser storage is available; timestamps
remain in UTC. General saves the workspace display name in the runnable host and
shows the host-assigned identity. Data & retention reports host configuration and
links to Storage. Change history shows the recent administration records shared
with your access. The remaining sections link to the existing management screens,
with workspace and instance scope stated before opening their controls.

In the runnable PostgreSQL host, **Organization** grants viewer, operator or owner access to an authenticated
actor ID or removes that access. Every change requires review and a reason.
The final owner cannot be removed. Role changes affect the next authorization
check, including an already open dashboard. Adding a member grants access; it does
not send an email or create a host login.

**Webhooks** creates a disabled endpoint from an approved workflow template and
event type. Inspect its signing credentials through the owner-only host link, then
review and enable it. Incoming JSON contains `id`, `type` and `input` and uses
HMAC-SHA256 over `timestamp + "." + raw_body`, with `x-loom-timestamp` and
`x-loom-signature` headers. Timestamps have a five-minute window. Duplicate event
IDs retain the same workflow; changed payloads with the same ID are rejected.
Recent deliveries link to actual runs. Disabling an endpoint prevents subsequent
deliveries; it does not cancel workflows already submitted.

Other embedding hosts supply these controls through their administration callbacks.
Instance retention and redaction remain explicit host configuration; the settings
page reports them without pretending a display-name edit changes execution policy.

## Find a run

The Runs page shows an authorized creation-time cohort. Its initial UTC range is
the preceding 24 hours and stays fixed while the page polls. **Latest 24 hours**
moves the range forward. Search, status filters, scope selection and pagination
narrow what you see. Bookmark the URL to preserve those filters.

Totals describe all matching authorized runs, not just the visible page. They are
current outcomes of runs created in the selected interval, not the number of runs
that finished during it. If a cohort exceeds configured scan bounds, narrow its
range or filters; Loom reports a limit rather than silently showing partial totals.
A host can increase trusted bounds, but doing so is not a capacity qualification.

Runs has two local views: **All runs** for the list and **Metrics** for cohort
outcomes and finish-time history. Both retain the selected filters. Open **Usage**
and **Capacity and limits** from the sidebar; they have their own pages rather
than duplicate Runs tabs. Existing collection URLs with `view=usage` or
`view=execution` still open the corresponding page with their selected cohort.

The main sidebar has separate **Workers**, **Sandboxes**, and **Capacity and limits** pages. Workers separates reported health,
connectivity and operation eligibility. Sandboxes links host-reported resources to
exact readable attempts, with separate lifecycle and cleanup observations. Stale
or missing observations have unknown current state; a cleanup request is not proof
of removal. Capacity owns instance admission controls and separately labels the
selected run cohort. Run filters do not narrow instance-wide commands or resource
reports. Use **Back to runs** to change the cohort while retaining a reviewed control.

**Workflows** shows the host's registered versions, operation/policy references,
input schema and verified run links. Linked runs are a host-supplied sample matching
the exact definition, not the complete run history. Definitions are authored in
code. Application/environment labels come from the host's explicit mapping; they
are distinct from workspace and instance identity. Unconfigured or unavailable
resource catalogs are stated explicitly.

The library uses compact cards with optional host descriptions and step/gate
counts. Activity bars count the last 24 hours of creation times in that linked
sample. Expand **Definition identity & input schema** to inspect registration
details. The [preview implementation audit](archive/design/dashboard-product-parity.md)
maps every concept screen to its live surface and qualification checks. The
concept's rate-policy editor remains proposed; current controls cover worker
capacity, outstanding operations and accounting budget.

Runs views use `view=all|metrics|usage`; Execution uses
`/execution?resource_tab=workers|sandboxes|capacity`. Old `view=execution` and
capacity/outstanding receipt links still open the owning page. Reopening a receipt
never submits a command. Inactive panels are not routinely queried except to
recheck a retained selection, draft, command or receipt. **Needs attention** is a
separate all-age inbox for unresolved issues, independent of the Runs date filter.

## Columns, saved views and live updates

**Columns & saved views** lets you choose optional public summary fields while
keeping workflow/run identity and status visible. The default columns are
Definition, Elapsed and Created. Hosts can narrow the chooser. Other supported
columns are Updated, Finished, Policy, Revision and Deadline; missing values show
**—**. Column selection does not add sorting or search fields. New pages are
ordered by newest creation; old workflow-ID pagination links remain compatible.
Search matches workflow names and run IDs.

Name a view and choose **Save current view** to save its collection tab, search,
status, fixed UTC range and columns in this browser. Up to ten views are stored
for the current host, instance, authorized scope and account. Reusing a name
updates it. Choose a saved view and **Apply view** explicitly; opening the page
never overrides a bookmark with local preferences. **Copy view link** carries
these filters and the current workspace, with no page cursor or action receipt.
Recipients still need host authorization. Saved views are local, not shared with
a team. They never contain run payloads, commands or authority references.

Visible runs update in place while you read. When membership of the current
bounded page changes, **Results changed · Refresh** replaces the Refresh label.
Click it to adopt the latest rows and page boundary. A row outside the latest
results becomes a placeholder without stale data, links or actions. Totals remain
current for the selected cohort. The chosen creation range stays fixed: use
**Latest 24 hours** to include runs created after its upper bound. Reloading or
changing filters also loads the current page.

Bulk selection stays attached to run IDs across filters and pages. A changed
revision or lost eligibility removes an unconfirmed target with a visible notice.
A prepared command retains its original targets and revision checks.

## Inspect a run and attempt

Open a run to see its identity, current state and permitted actions above five views:

| View | Contents |
| --- | --- |
| Execution | Horizontal dependency graph above the selected step/attempt inspector and run history |
| Logs | Selected-attempt activity, pause/follow, filters and captured logs |
| Output | Result, product inspection, evaluation comparison and authorized artifacts |
| Decisions | Current approval candidates and retained decisions |
| Usage | Run/attempt token coverage, reports and operation accounting evidence |

Select an operation step, then an attempt. Tab links retain that exact selection;
earlier attempts remain evidence after a verified retry. A step shown as **Waiting
to retry** failed under its automatic retry policy; the failed attempt's Retry
history states the next attempt number, delay and not-before time. **Sleeping** steps
hold no worker; **Skipped** steps did not meet their `run_if` condition and ran no work. Evaluation quality in
Output is separate from workflow completion. Missing evidence is described in its
own view. Older evidence bookmarks without a tab open the corresponding view.

On desktop, the horizontal graph spans the content width. Below it, the selected
step/attempt inspector is on the left and run history is on the right. Evidence uses
normal page scrolling, without a fixed-height inner pane. At narrow widths,
selecting a graph step opens the inspector; **Back to graph** returns focus to it.
Graph pan/zoom and disclosures survive tab changes and live refreshes.

The Execution panel also offers an optional **Timeline**. Graph remains the default.
Timeline places recorded queue and engine-execution intervals on a shared UTC axis.
Steps have compact summary timelines with separate recorded intervals and gaps.
Expand a step to see its dependency waits, approval waits and individual attempts
in recorded start order. Every click on a step summary toggles its children and
selects that step in the inspector. Only the selected summary, attempt or wait
is highlighted, with a left accent; collapsing a step keeps it selected. Retries and repeated waits start expanded; simple steps
stay compact. **Expand all / Collapse all** and individual disclosure choices
survive live updates and in-place navigation. Exact selected evidence opens its
group on a fresh mount. Attempt labels/bars open the exact attempt; wait links
select an individual occurrence in **Step wait history**. The attempt list remains
available during wait inspection, with the selection accent on the wait header
and unrelated attempt details hidden. Use 1×–8× zoom and scroll
for short intervals. The graph and inspector/history geometry are unchanged.

The timeline uses `Loom.attempts/4` with `include_waits: true`, paging 40 records
(attempts and waits) at a time. Summaries describe the current page; split steps
show how many records remain on other pages. All pages share retained-history
bounds. New attempts, wait occurrences or eviction can invalidate a cursor;
**Refresh history** starts again. Exact selection and zoom survive paging.
Off-page wait evidence is explicitly unavailable rather than silently replaced.
Event-retention notices remain separate.

Each dependency/approval occurrence retains its recorded boundaries and outcome.
An open wait has no estimated end; missing or reversed endpoints remain unmeasured.
A dependency wait's link to the following admitted attempt is recorded by the engine,
never assigned by timeline position. Retries do not repeat a previous wait.
Retention is bounded to 64 occurrences per step/kind and 256 archived occurrences
per workflow, plus each current wait. Coverage notices disclose earlier missing
records, including intervals overwritten before this change. Root steps have no
dependency wait. Dependency duration includes engine readiness processing delay.
Selecting an attempt in Timeline reveals any explicitly instrumented model/tool
calls beneath it. Select a call to inspect its reported outcome, endpoints and
parent. These records cover only instrumented calls, with a limit of 64 per
attempt. Missing finishes remain unknown after the attempt ends; reports outside
the engine's timing range show a notice instead of a bar. Selected [CLI adapters](archive/design/provider-spans.md) supply explicit spans.
Codex/Claude intervals are labeled observed and include event buffering/delivery;
OpenCode uses reported tool endpoints. Arbitrary activity and child runs are not
converted into spans. The demo's **Start a sample run**
button records synthetic calls; existing runs are not backfilled.
Missing endpoints stay unmeasured, clock-order errors are explicit, and an
uncertain external effect may outlive the recorded engine interval. The graph
remains the source for dependency relationships; timestamp overlap is not causality.

**Run history** is visible beside the inspector in Execution, containing durable
events and command receipts. It stacks below the inspector on narrow screens. **New run updates**, failure evidence links and older History
bookmarks lead to this section. It is supporting audit information, not a separate
top-level tab. Paused Logs
stay frozen and indicate new activity separately; **Resume following** reads the
available retained window. Logs always belong to the selected attempt, not a
merged whole-run stream. These detail views reuse bounded SDK reads; switching
tabs does not currently suppress the other detail evidence queries.

Run links preserve the originating list's workspace, view, fixed creation range,
search, status, columns and page. **Back to runs** and the Runs breadcrumb restore that
cohort, including after reloading a copied detail link. A cursor that no longer
matches the cohort produces a visible error; **First page** clears the cursor
while retaining the filters. Switching workspaces discards the old context.

Step, attempt, approval and log/activity bookmarks remain exact and authorized.
Unavailable or malformed evidence selections do not substitute another attempt.
Presentation-only navigation keeps a reviewed confirmation bound to its original
command; selecting another run, step or bound attempt clears that confirmation.
A full reload does not persist an unsubmitted confirmation.

**Created** is the workflow creation timestamp. **Total elapsed** includes waiting
since creation, rather than just execution. Selected-attempt evidence shows its
recorded execution duration and queue wait when both queue/start timestamps exist;
unknown timing remains **—**. A failed workflow does not establish that an operation
failed. The summary shows a recorded workflow stop reason from the latest bounded
history when available, or an explicit unavailable explanation with a history link.

Use the event history to understand transitions. Activity can be truncated or
expire under its own bounds. Retained attribution/report history is distinct from
that rolling log. Model labels and token measurements are reported observations;
unknown values are not zero and do not establish verified charges.

Artifact links are supplied by the host. Their presence does not mean the engine
stores the file. An expired/unavailable artifact needs the host's storage policy;
restoring workflow rows does not restore external bytes.

## Take an action

| Action | What to check first |
| --- | --- |
| Approve/reject | Review the exact gate candidate and evidence. Approval applies to that revision. |
| Cancel run | Read the affected state and give a reason. An in-flight external effect may remain uncertain. |
| Pause / Unpause run | Give a reason. A paused run starts no new attempt and a running step stops at its next call; the run page shows who paused it, when and why. [Pausing a run](execution-primitives.md#pausing-a-run). |
| Answer question | On a step waiting on a question it asked in code. The run page lists open questions; the form shows the question and its answer schema and takes the answer as JSON. [Asking a person from agent code](execution-primitives.md#asking-a-person-from-agent-code). |
| Complete or skip step | On a step waiting with no attempt running. Choose completed (with an output, as JSON) or skipped, and give a reason; the steps after it proceed. [Completing or skipping a stuck step](execution-primitives.md#completing-or-skipping-a-stuck-step). |
| Move timer | On a sleeping or waiting step. Give seconds from now (0, the default, fires it now) and a reason; a sleep wakes, a wait times out, at that time instead of its own. [Moving a step's timer](execution-primitives.md#moving-a-steps-timer) |
| Score run | On a running, paused or finished run. Give a score name, a number and an optional comment; the run page lists its scores with who gave them. [Run scores](execution-primitives.md#run-scores) |
| Rewind from this step | On a finished run, from the selected step. Optionally give the step a corrected input (JSON); the new run's page names what it was rewound from and the corrected step. |
| Check outcome | Inspect existing evidence for an uncertain attempt; this does not resume it. |
| Stop external work | Request a host-owned cancellation fence. A request is not proof the remote work stopped. |
| Resume workflow | Confirm that the recorded evidence permits continuation. It does not repeat a completed effect. |
| Retry | Require verified retry-safe evidence for the exact attempt; a new attempt consumes existing limits. |
| Schedule retry | Review the exact retry target and UTC not-before time. This is not a recurring schedule. |

Actions require host opt-in and current authorization. Confirmation does not grant
permissions. If a command reports stale revision, refresh and review the new state.
If it reports unknown durability or loses its response, preserve its command identity
and inspect the existing receipt before trying again.

**Cancel / Pause / Unpause all matching** on the Runs list acts on every run the
current filters select, after showing how many match and the first ones;
see [bulk actions on a search](execution-primitives.md#bulk-actions-on-a-search).
A run started detached from another run's step links back to it.

For bulk cancellation or retry, review the frozen list of selected targets and
reason. Each target is still authorized individually. A batch can have mixed
accepted/rejected outcomes. Reopening its receipt URL reads results; pending items
only proceed through explicit **Continue this batch**.

## Capacity, usage and schedules

Local worker counts describe execution in the current host. They do not prove
remote executor availability. Outstanding reservations track unresolved admitted
work, which may persist after a local worker exits. Instance-wide limits require
separate administrative authority and can be shared by several scopes.

Setting the local worker limit to zero pauses new local starts. Closing outstanding
admission rejects new admissions; it does not cancel existing work or retry earlier
denials when reopened. Review the scope of a setting before changing it.

Usage panels separate verified accounting from host-reported measurements. Resolve
unknown reservations through the host's evidence/reconciliation process. Changing
a displayed token report does not settle a financial charge.

The optional **Cron jobs** page manages recurring submissions using numeric five-field cron expressions in an IANA timezone or fixed UTC intervals, and one-off runs at a UTC start time. Every new schedule starts paused. Pause a schedule to
prevent future occurrences; it does not cancel runs already created. Manual trigger
and automatic occurrence authority are checked separately. Refreshing a schedule
or command receipt never triggers another occurrence. Cron cadence labels show the
selected timezone; start and history timestamps stay in UTC. See
[timezone scheduling](scheduling.md) for skipped/repeated local times.

## Connection and access changes

Live views recheck host/native authorization. Revocation clears data on a subsequent
refresh; it cannot recall content already delivered to the browser. After reconnect,
use the displayed snapshot and receipts as current evidence. Expired event cursors
produce a history-boundary notice and recover to available history.

For missing runs, check the workspace, UTC range and current permissions before
assuming data was lost. For an unavailable panel, inspect the host/database logs and
[troubleshooting guide](troubleshooting.md); do not change storage backends.

Developers mount the views and enable individual controls using the
[dashboard integration reference](../packages/loom_dashboard/README.md).
To read [encrypted payloads](payload-encryption.md#viewing-encrypted-data-in-the-dashboard),
set a codec endpoint on the mount or under Settings › Appearance.

Declared child runs appear beneath the selected timeline attempt with their own
status and an **Open child run** link. Each child header links back to the exact
parent step, attempt and optional model/tool span. Child timelines stay in their
own run, because they can continue after the parent finishes. The sample includes
nested and failed child runs. Links require explicit host submission references;
legacy runs and arbitrary CLI subagents are not backfilled. See the
[child-run contract](archive/design/child-runs.md).

## Storage lifecycle

`/storage` shows account quota usage, exact-scope charges and archive/import summaries,
and the independent recovery authority state. It reads at most the first 32 archives
and import batches; use paginated lifecycle APIs for complete history. It supplies
observations, while lifecycle mutations use the reviewed SDK/API commands.
Current authorization is checked on refresh; failure clears previously loaded data.
A trusted resolver can implement `lifecycle_read(access, action, command)` with
`Loom.Client.Lifecycle` for a remote service. Credentials come from the host resolver.
See [storage lifecycle](storage-lifecycle.md) for configuration and limitations.
