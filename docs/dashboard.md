# Using the dashboard

Loom Dashboard runs inside the application that owns your workflows. Your host
chooses which instances/scopes you can see and which actions are enabled. The
[runnable demo](getting-started.md) includes sample actions; another integration
may intentionally expose read-only views.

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

Runs has four views. **All runs** opens by default and keeps the run table close
to the top. **Metrics** contains cohort outcomes and finish-time history. **Usage**
contains cohort accounting and authorized instance budget controls. **Execution**
contains cohort execution/reservation observations, instance capacity controls,
host executor inventory and API diagnostics. Each panel states its scope; run
filters do not narrow instance-wide commands or host-wide observations.

The selected view is bookmarked with `view=all|metrics|usage|execution`. Switching
views preserves collection filters and in-progress control reviews. Existing
receipt links without a view open the owning panel; reopening a receipt never
submits a command. Inactive panels are not routinely queried, except when needed
to recheck a retained selection, draft, command or receipt. The current **Needs
attention** shortcut covers approvals only within the selected creation range.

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
earlier attempts remain evidence after a verified retry. Evaluation quality in
Output is separate from workflow completion. Missing evidence is described in its
own view. Older evidence bookmarks without a tab open the corresponding view.

On desktop, the horizontal graph spans the content width. Below it, the selected
step/attempt inspector is on the left and run history is on the right. Evidence uses
normal page scrolling, without a fixed-height inner pane. At narrow widths,
selecting a graph step opens the inspector; **Back to graph** returns focus to it.
Graph pan/zoom and disclosures survive tab changes and live refreshes.

The Execution panel also offers an optional **Timeline**. Graph remains the default.
Timeline places recorded queue and engine-execution intervals on a shared UTC axis.
Each retained attempt appears immediately as a flat row, including retries.
Attempt labels and bars open exact evidence in the inspector; gates keep their
existing approval-wait row. Use 1×–8× zoom and scroll for short intervals. Mode,
zoom and retained-history page survive links and reloads. On mobile, **Back to
timeline** returns to the selected row.

This view pages through retained attempts in definition/attempt order, with 40
rows per page, including older retries outside the snapshot's latest five.
Unattempted steps remain selectable. All pages share timing bounds
from the retained history. If retries or retention change page membership, use
**Refresh history** to start again; status updates alone keep the page valid.
The selected attempt and zoom survive paging. Reads exceeding the bounded history
scan show an explicit error rather than partial results. Event-retention warnings
stay separate.
Gate rows show the latest recorded approval wait. A closed wait shows its duration
and outcome; an open wait shows its recorded start without an estimated end.
Repeated waits disclose earlier intervals omitted from this view. Runs created
before timing capture show unavailable boundaries or unknown earlier coverage.
Select a step in Timeline to see **Latest step waits** in the inspector, with
recorded duration, start/end boundaries, outcome and coverage. Dependency waits
measure the engine's recorded waiting state, including readiness processing; they
are independent of the selected attempt. The latest dependency wait is also
visible as a gray segment on the same horizontal track in the first visible row for that step on each page,
with its own label and step-inspector link. It does not alter attempt durations
or repeat on every retry. Open waits show known boundaries without an estimated
end. Root
steps have no dependency wait. Wait evidence comes from the current history page;
if the selected step is off-page, its wait evidence is explicitly unavailable.
Model/tool/child-run spans are not plotted.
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
| Check outcome | Inspect existing evidence for an uncertain attempt; this does not resume it. |
| Stop external work | Request a host-owned cancellation fence. A request is not proof the remote work stopped. |
| Resume workflow | Confirm that the recorded evidence permits continuation. It does not repeat a completed effect. |
| Retry | Require verified retry-safe evidence for the exact attempt; a new attempt consumes existing limits. |
| Schedule retry | Review the exact retry target and UTC not-before time. This is not a recurring schedule. |

Actions require host opt-in and current authorization. Confirmation does not grant
permissions. If a command reports stale revision, refresh and review the new state.
If it reports unknown durability or loses its response, preserve its command identity
and inspect the existing receipt before trying again.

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

The optional Schedules page manages recurring UTC submissions. Pause a schedule to
prevent future occurrences; it does not cancel runs already created. Manual trigger
and automatic occurrence authority are checked separately. Refreshing a schedule
or command receipt never triggers another occurrence.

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
