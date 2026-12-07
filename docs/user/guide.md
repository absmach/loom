# A clearer way to work with Loom

Loom helps you follow work that passes between software, AI agents and people. It remembers what was requested, what ran, what needs a decision, and what evidence supports the result—even when a worker disconnects or the application restarts.

You do not need to understand the engine to use the dashboard. Start with one run, learn how to read its steps, and follow the links here when a new concept appears.

::: {.learning-paths}
**New to Loom?** Read [the big picture](#the-big-picture), complete [your first run](#your-first-run), then learn [how to read a run](#reading-a-run).

**Reviewing work?** Start with [approvals](#approvals-and-decisions) and [evidence](#outputs-and-evidence).

**Something has stopped?** Open [Needs attention](#needs-attention), then use the [recovery guide](#recovering-interrupted-work).

**Managing the service?** Read [capacity](#capacity-and-limits), [usage](#usage-and-budgets), and [storage](#storage-and-retention).
:::

This handbook describes this version of the Loom dashboard. Your application controls the workspaces, workflow definitions, integrations and actions available to you. A missing button can mean that your role or application does not offer that action. Examples labelled **illustration** explain a possible workflow; **demo** refers to the included deterministic sample, which makes no paid model calls.

## The big picture

Think of Loom as the shared record and coordinator for a piece of work. An application asks for an outcome. Loom follows the registered workflow, makes eligible steps available to workers, pauses at required human decisions, and keeps the history.

An AI agent may do some of that work. Other steps can call an ordinary service, transform data, validate a result or publish an approved artifact. A workflow does not need AI in every step—or at all.

![An application submits a request to Loom. Loom coordinates workers and human decisions while retaining progress and evidence.](system.svg)

### Embedded or shared service

Loom can run inside an application through its SDK, or as a shared service that independent applications and workers connect to. The workflow concepts are the same in both deployments. The dashboard is a view into the Loom instances and scopes that its host authorizes; it is not a separate scheduler with a second copy of your runs.

A shared deployment can serve several applications while keeping their records scoped. That is why the interface identifies the application and workspace, and why some operational limits affect more than the run you are currently viewing.

### A running example

Imagine a team preparing a product brief. A drafting step writes a proposal, a checking step examines it, a person reviews the evidence, and an approved step can publish the result. The team wants to answer four questions:

1. What is happening now?
2. What did the software or agent actually produce?
3. Who needs to decide what happens next?
4. If something stopped, is it safe to continue?

Loom connects these answers to the same run. You can move from its current status to an exact attempt, its output, the decision made about it and the events that followed.

### What the application owns

In this guide, **host** means the application or service that provides your Loom dashboard, connects it to your account and configures its integrations. Your host might be the included demo or your organization’s own product.

The application using Loom decides what work means, which agents or services perform it, who may see it and what counts as acceptable evidence. Loom applies those configured rules. It does not invent your company's approval policy, provide an agent account, or turn an arbitrary prompt into a trusted production workflow by itself.

A future application might have a coordinator agent delegate coding tasks to several agents. That application would own the planning and agent choices; Loom would record and coordinate the resulting workflows. That scenario is an integration pattern, not a separate Jarvis application included in this dashboard.

**Keep in mind:** a successful request means Loom accepted a command. The run's eventual outcome is a separate fact you observe in the dashboard.

## Workspaces and identity

The workspace selector determines which host-authorized area you are viewing. Check it before submitting work, approving a result or changing a setting. The name in the sidebar and breadcrumb is the workspace's display name.

Other labels answer different questions:

| Label | What it tells you | Example |
| --- | --- | --- |
| Workspace | Which area of work you are viewing | Editorial team |
| Application | Which application supplies this workflow catalog | Brief Studio |
| Environment | Which deployment the application reports | Development or Production |
| Instance | Which Loom coordinator and shared controls own the work | An operator-managed service instance |
| Tenant or account | Which customer/account boundary the host authorizes | Your organization or customer account |
| Resource scope | A further host-defined boundary for these records | A project or category of runs |

The application and environment labels are supplied by the host. They are display information; changing a workspace's display name does not rename the application, move its data or switch the environment. An environment label alone is not proof that it is safe to run destructive work there.

![Application and environment identify a deployment. Two workspaces can share one Loom instance and therefore share its capacity limits, while keeping separate authorized records.](workspaces.svg)

### Shared controls need special care

Two workspaces can use the same instance. Their workflow records can remain separately authorized while their local worker ceiling or admission budget is shared. Read the scope shown on a confirmation screen: **this workspace**, **selected runs** and **entire instance** are different scopes.

Workspace selection never grants access by itself. The application checks current permission when reading data and when carrying out a command. A bookmarked link may stop working if your membership changes.

In the local demo, Studio and Review share a durable instance. Some native demo configurations also expose a separate ephemeral Sandbox workspace. That workspace name is different from an execution sandbox on the Sandboxes screen; ephemeral runs disappear when that test instance restarts.

## Workflows, runs, steps and attempts

These four words describe different layers of the same work.

| Concept | Plain meaning | Product-brief example |
| --- | --- | --- |
| Workflow definition | The versioned recipe for the work | Draft → Check → Review |
| Run | One execution of that recipe with particular input | Prepare a brief for the autumn launch |
| Step | A named part of the recipe | Draft the proposal |
| Attempt | One recorded execution of a step | The first draft invocation, then a verified retry |
| Operation | A registered kind of work a worker can perform | A versioned drafting operation |
| Dependency | A condition that an earlier step must satisfy | Check waits for Draft's output |
| Gate | A required decision before work may proceed | A person approves the checked proposal |

![A workflow definition creates separate runs. A run contains steps, and a step can retain more than one attempt.](run-anatomy.svg)

A run keeps the definition it was submitted with. Publishing a new workflow version does not silently change the recipe of an existing run. This makes later inspection meaningful: you can see which version, inputs and attempts produced the result.

### Why attempts matter

Suppose drafting stopped after contacting an external service. Later, an operator establishes that retrying is safe. The retry becomes a new attempt with its own identity, evidence and possible cost. The original attempt stays in the history.

When comparing output or diagnosing a failure, check the **run**, **step** and **attempt** together. The same step name may appear in several attempts or loop iterations. A result from an earlier attempt does not prove what happened in the current one.

The Workflows page is a catalog of registered definitions. Runs is the list of actual executions. A catalog card's linked sample of runs is useful for discovery, but it is not necessarily the complete run history.

### Creating and changing a workflow

Workflow authors define the recipe in code or a supported declarative definition. They choose registered operations, inputs, dependencies, decisions, limits and the evidence required for effects. The authoring CLI and MCP tools help an author discover supported contracts, scaffold a definition, validate it and test it with controlled fixtures. They do not upload arbitrary executable code into a running worker.

A typical change has six stages:

1. **Describe the outcome and input.** Decide what a successful run should produce and what information it needs.
2. **Choose the work.** Use registered operation versions and connect their dependencies; add the required approval gates and bounds.
3. **Validate.** Check the definition and available contracts. Validation alone does not prove that a real external integration works.
4. **Test.** Run reviewed local fixtures and inspect the expected output, failure and decision paths.
5. **Review and deploy.** The host owner registers the trusted definition and compatible worker operations through its deployment process.
6. **Observe a run.** Submit through the application's approved interface and verify the actual result and evidence.

The Workflows screen lets a user inspect what is registered, including versions, input schema and available run links. It does not edit or deploy the definition. Ask the workflow's owning application team for a change when the recipe itself is wrong. An AI coding agent can assist with authoring through the public tools, but registration, host authorization and approval requirements still apply.

## Your first run

The included demo is a useful way to learn the controls. Its operations and usage observations are fixtures. It does not send prompts to paid agents or represent real model billing.

### Complete the sample

1. Open Loom and sign in.
2. On the local stack, open **Workflows** and start `sample`. In the example host, open **Runs** in the **Studio** workspace and choose **Start a sample run**. Either creates an actual run in the local instance.
3. Open the new run. Watch the draft and review work advance through the graph. Steps waiting for a dependency are not broken.
4. Select the draft step and inspect its input, output and available evidence. Notice the attempt identity and the workflow version.
5. When the approval gate is waiting, read the candidate and its supporting checks. Choose **Approve step** if you want to accept that sample result.
6. Review the confirmation and confirm it. The sample can then reach **Completed**.
7. Reload the page. The completed run, attempt evidence and recorded decision remain available in the durable demo instance.

If the sample form is absent, your host may not provide it. Use the application's own workflow submission path or ask the application owner which existing run is appropriate for learning. The generic Workflows catalog is not a visual workflow editor or a universal launch button.

### Look at what changed

A new request produced a new run. Worker execution produced attempts and outputs. Your approval produced a recorded decision. The final status describes what the configured workflow finished, rather than every possible downstream business outcome.

For example, completing a “prepare brief” workflow can mean the reviewed brief is ready. It does not mean someone emailed it to customers unless a publishing or delivery step actually did that and supplied the relevant evidence.

::: {.guide-note}
**A useful first habit:** before acting, read the workspace, workflow version, selected attempt and proposed action. Those four details prevent many mistakes.
:::

## Finding your way around

Use the sidebar for the main areas. **Search pages** or **Ctrl/Cmd+K** finds a page by name. On a small screen, open the navigation drawer. **User guide** opens this handbook in a separate tab; **Help for this page** opens the relevant chapter without losing your current run or form.

| Screen | Use it when you want to… |
| --- | --- |
| Overview | Understand recent activity and the measurements behind the summary |
| Runs | Find a particular execution or inspect a bounded group of runs |
| Needs attention | Find unresolved decisions, failures or holds, including older work |
| Sessions | Follow related runs linked to one conversation or request |
| Events | Find retained events and open their place in a run's history |
| Scheduled runs | Inspect one-off delayed retries and their due times |
| Cron jobs | Manage recurring workflow schedules |
| Webhooks | Connect approved incoming events to workflow submission |
| Workflows | Inspect the host's registered workflow definitions and versions |
| Workers | See reported execution capability, health and freshness |
| Sandboxes | See host-reported execution environments and cleanup observations |
| Capacity and limits | Understand waiting work and authorized instance-wide limits |
| Usage | Inspect consumption, accounting coverage and available budget controls |
| Storage | Inspect supported archival, retention and service recovery controls |
| Settings | Find workspace details, appearance, access and operational settings |
| Organization | Manage host-supported membership and roles |

### Dates and filters

Runs has two views: **All runs** shows the list; **Metrics** shows outcomes and duration statistics for the same selected group, along with finish-time history. Switching between them keeps your filters. Open **Usage**, **Workers**, **Sandboxes** and **Capacity and limits** from the sidebar.

The Runs page initially uses a fixed recent creation-time range. **Latest 24 hours** moves that range forward. It does not slide forward on every live refresh. A run created before the range may still be active but absent from this list.

Search, status and scope filters narrow the displayed group. Use **Needs attention** for unresolved work across ages. It is not restricted to the Runs date filter.

Saved views and appearance preferences live in your browser. A copied view link carries its filters; it does not grant access to the recipient. Workspace and current authorization still apply.

## Reading a run

Start with the run's overall status, then follow the graph to the step that is active, waiting or blocked. Select that step and inspect its exact attempt. The detail page connects execution, activity, evidence, decisions and usage.

![An illustrated run detail: overall state at the top, a dependency graph in the center, and exact-attempt evidence underneath. The illustration is a reading map, not a screenshot of live data.](reading-a-run.svg)

### A practical reading order

1. **Identity:** verify workspace, workflow name/version and input.
2. **Current state:** find the step that explains why the run has not finished.
3. **Dependencies:** see what that step is waiting for and which earlier output it uses.
4. **Attempt:** choose the execution you need, rather than assuming the newest visible log describes every attempt.
5. **Evidence:** read output, reports, checks, artifacts and relevant activity.
6. **Action:** review an available decision or recovery action only after understanding that evidence.

The graph explains relationships. The timeline explains when recorded work happened and where time was spent. A long elapsed duration can include approval waiting, a signal wait, resource admission or a stopped external operation; it is not necessarily time spent generating tokens.

### Timeline and history

Expand a step or attempt to inspect retained occurrences. A step that ran repeatedly can have more history than the compact summary shows. Follow history pagination instead of assuming the visible tail is complete.

Model and tool spans are supplied by instrumented producers. Missing spans mean that detail is unavailable, not that no tools or model calls occurred. Truncated activity is also different from a complete transcript.

Live refresh keeps the view current, but it does not approve, retry or resume work. If the list announces **Results changed · Refresh**, refresh to adopt the new page membership. Existing selection and evidence remain subject to current access checks.

## Understanding status and waiting

A status tells you where a record is in its lifecycle. Its reason and evidence tell you what to do. Workflow states and individual step states are related, but they are not interchangeable.

| What you see | How to interpret it | What to inspect next |
| --- | --- | --- |
| Work is running | The run has active or eligible work | Current step, worker observations and recent events |
| Waiting for a dependency | An earlier required result is not ready | The upstream step |
| Waiting for approval | A decision is required | Candidate, checks and the current gate |
| Waiting for a signal | The definition expects a named external input | The required signal and its owner |
| Waiting for capacity or admission | A limit or policy prevents a new operation from starting | Capacity, budget and the recorded reason |
| Suspended | Execution stopped and needs a supported recovery decision | The original attempt and outcome evidence |
| Failed or rejected | Work or a required decision did not succeed | Failure reason or recorded rejection |
| Cancelling | Cancellation is in progress | Observed execution and cleanup state |
| Cancelled | The workflow reached its cancellation outcome | Any separate external-effect or cleanup evidence |
| Completed | The configured workflow reached its successful end | The actual output and evidence of any intended external result |

A worker can report “connected” while being ineligible for a particular operation. A run can remain unresolved even though no local process is actively running it. Conversely, stopping a local process does not prove that an external provider stopped doing work.

### Time is not proof

A due time means work is eligible to be considered, not that it started at that instant. A timeout means the caller did not obtain a timely result, not necessarily that the operation did nothing. An old heartbeat means current health is unknown, not automatically unhealthy.

When the reason is unclear, use the exact attempt and its events. Avoid repeatedly clicking actions to see whether the state changes; a command with an unknown outcome needs investigation, not a stream of new requests.

## Approvals and decisions

An approval is a decision about a particular candidate and its evidence. It is not a blanket approval for any later result that happens to use the same step name.

Before approving, read the candidate output, relevant checks and supporting artifacts. Confirm that they belong to the selected run and attempt. Your application's policy determines which people may decide and which evidence is required.

### Review and confirm

1. Open the waiting gate or its item in Needs attention.
2. Inspect the candidate and the evidence the application makes available.
3. Choose the appropriate supported action, such as **Approve step** or rejection.
4. Read the confirmation: target, decision, reviewed revision and any requested reason.
5. Confirm, then observe the recorded result and subsequent run progress.

The confirmation preserves the reviewed target. If the candidate, permission or relevant revision changes before execution, Loom can reject the stale decision. Read the new state and review again; do not treat the rejection as permission to force an older approval through.

### Approval history

Approval history shows retained decisions, the recorded actor, outcome and the evidence identity. Follow its links to the corresponding gate and events. A historical approval does not mean that a different current attempt has already been approved.

If your role permits reading but not deciding, the evidence can remain visible while action buttons are absent. Ask the application owner for the appropriate permission rather than switching workspace labels or sharing another person's session.

**Example:** the brief's check passes, but you notice a factual mistake in the candidate. A green automated check does not replace your review. Reject or follow the application's correction procedure instead of approving solely to unblock the queue.

## Outputs and evidence

Loom presents several kinds of evidence because each answers a different question.

| Evidence | What it is useful for | What it does not establish by itself |
| --- | --- | --- |
| Output | The structured result returned by an attempt | Independent verification that every claim is true |
| Activity | Bounded, redacted observations during execution | A complete or permanently retained transcript |
| Attempt report | A retained host report tied to an exact attempt | Verified financial settlement |
| Checks | Product-specific passed, failed or unknown assessments | That unreported checks ran |
| Artifact | A linked file such as a report, patch or document | Permanent availability or permission to download it |
| Receipt | Evidence or acknowledgment tied to a specific operation or command | Success of an unrelated operation |
| Events | Recorded lifecycle changes | Every detail of an external system's execution |

![Execution produces different evidence: output explains the result, activity explains observed progress, artifacts hold files, decisions record review, and accounting tracks verified charges.](evidence.svg)

### Follow exact references

When a report mentions a source attempt, child run, artifact or decision, follow that reference. It is more reliable than comparing similar names or timestamps across runs. A comparison view may compare a candidate with a baseline, but it must still say which identities and checks were compared.

Artifact availability can be **available**, **omitted**, **expired** or **unavailable**. These states mean different things. An expired download is not proof that the operation failed; a missing file is not proof that it never existed. Ask the owning application about retention and recovery.

Downloads recheck access. Copying a dashboard link or retaining an old browser tab does not grant permanent permission to the underlying bytes.

### Be precise about unknowns

A missing measurement is unknown, not zero. An unreported check is unknown, not passed. A host can deliberately omit sensitive material. Read coverage, truncation and provenance labels before drawing conclusions or sharing a report as complete evidence.

## Needs attention

Needs attention is the place to find unresolved work across time. It can include approvals, failed or suspended execution, admission holds and other conditions that need a supported decision. It is an inbox of issues, not merely a list of runs created today.

Start with the issue's reason. Open the linked run and exact step or attempt. The next action depends on the underlying condition:

- **Approval:** inspect the candidate and decide if you are authorized.
- **Budget or capacity hold:** identify the relevant limit and its scope before asking an administrator to change it.
- **Uncertain effect:** inspect the original external outcome before continuing or retrying.
- **Failed operation:** read its reason and the evidence required for the supported retry path.
- **Unavailable worker or resource:** compare current observations with the operation's requirements.

A visible issue does not guarantee that you have authority to resolve it. The application may allow broader observation than mutation.

### A short triage routine

Ask: **What is blocked? What evidence do we have? Who owns the next action?** Record the original run and attempt identities when handing the issue to someone else. “The draft is broken” is much less actionable than a link to the exact attempt and its failure reason.

If the inbox is empty but a run is still progressing slowly, inspect the run directly. Some expected waits are ordinary workflow behavior rather than actionable failures. The dashboard reports the host's available evidence; it cannot infer missing external observations.

## Recovering interrupted work

Recovery is where Loom is deliberately careful. A disconnected worker or lost reply can leave uncertainty about an external action. The provider might have created a document, charged for a request or changed a repository before communication stopped.

**Do not infer “nothing happened” from a timeout.** Start with the original attempt and preserve its identity.

![Recovery decision tree: inspect the original outcome. Verified completion can support continuation; verified retry safety can support a new attempt; unknown outcomes remain unresolved.](recovery.svg)

### Four actions with different meanings

| Action | Purpose | Important distinction |
| --- | --- | --- |
| Check outcome | Ask the configured inspector about the original operation | It reads existing evidence; it does not launch replacement work |
| Continue / resume | Advance using verified original completion evidence | It does not create a fresh execution of the original effect |
| Retry operation | Start a separate attempt after verified retry safety | It can do new work and incur new cost |
| Cancel external work | Request cancellation or a fence for the original effect | A request is not proof that the external system stopped |

Your application may expose only some of these actions. The operation adapter must support the corresponding evidence and policy.

### Work through an interruption

1. Open the suspended or failed run and select the original attempt.
2. Read the last known state, external references, reports and relevant events.
3. Use **Check outcome** when offered. Review what the inspector actually established.
4. If completion is verified, review the available continuation command.
5. If retry safety is verified, review a retry command and its new attempt/cost implications.
6. If the outcome remains unknown, keep it unresolved and involve the owner of the external system.

The demo's verified-retry fixture uses a durable fence before its draft write. That makes a particular retry safe in that fixture. It does not establish retry safety for every arbitrary API or coding agent.

### Lost replies and repeated clicks

Commands have stable identities so the same reviewed request can be recognized after a lost reply. A saved receipt link reads the command's outcome; opening it does not submit the action again. If the UI offers an identical retry for an uncertain request, keep the original request unchanged. A fresh command ID is a new request, not a repair of the old ambiguity.

Bulk cancellation and bulk retry still produce individual results. Some items may succeed while others are rejected, withheld or pending. Review each result; one accepted batch request does not prove every run changed.

## Agents, workers and sandboxes

These terms often get used together, but they describe different responsibilities.

| Term | Meaning |
| --- | --- |
| Agent | Software that reasons about a task and may call tools or a model |
| Worker | A process that accepts and executes an eligible operation |
| Provider | The service supplying model inference or another external capability |
| Sandbox | An isolated execution environment used for particular work |
| Coordinator | The Loom process that owns durable workflow progress and decisions |
| Adapter | The integration that translates Loom's operation contract into work on an external system |

A worker can invoke an agent inside a sandbox, and that agent can use a provider. A worker can also perform a deterministic transformation without an agent or sandbox. The dashboard does not assume that these relationships always exist.

### Workers

Read health, connectivity, operation eligibility and observation freshness separately. A worker's capability says what it reports it can execute; it does not prove that it has a free slot now. An old or missing report leaves current health or capacity unknown.

Worker inventory may combine real observations and clearly labelled host fixtures. The demo's healthy/degraded/stale examples illustrate states; they are not paid agents waiting to take work.

### Sandboxes

The Sandboxes screen shows host-reported environments and their links to readable attempts. Inspect lifecycle and cleanup observations separately. Requesting cleanup does not prove that a sandbox has disappeared. A stopped worker also does not prove that every external process or resource has been removed.

Airlock is an optional integration for execution and gateway control. It requires a compatible runtime and configuration outside the dashboard. Seeing the Sandboxes page does not itself mean Airlock is connected or a live provider has been qualified.

## Capacity and limits

Capacity explains why eligible work may have to wait. Several independent limits can apply at the same time; raising one does not remove the others.

![Work passes through independent controls: admission policy and budget, outstanding-operation allowance, eligible worker capacity, then execution. This is a conceptual map, not a promise about internal check order.](capacity.svg)

| Control | What it governs | What it does not tell you |
| --- | --- | --- |
| Local worker limit | How many local operations may start concurrently | Total remote worker or provider capacity |
| Outstanding-operation limit | How much admitted work may remain unresolved | How many local processes are currently busy |
| Named pool | A configured shared resource/admission policy | Capacity of every external account or sandbox |
| Budget | Whether new work can reserve the configured allowance | A provider's actual invoice or credit balance |
| Workflow limits | Bounds within one workflow, such as attempts or duration | Instance-wide remaining capacity |

Outstanding work can remain reserved while it is remote, queued or awaiting a verified outcome. A local worker slot can be free while the original operation still holds an admission reservation.

### Changing a limit

Only authorized administrators receive the controls. Read the current revision, old value, new value and scope. Supply the reason, review and confirm. A concurrent change can make your proposal stale; inspect the new value before trying again.

A local worker limit of zero pauses new local starts while active work continues. Closing outstanding admission refuses new admissions while already admitted work keeps its reservations. Neither action cancels existing effects or proves that external resources were cleaned up.

The selected cohort counts only the runs in its filter. Other workspaces or older runs can consume shared resources. Do not subtract visible activity from an instance limit and treat the result as guaranteed free capacity.

Increasing a limit does not automatically replay failed work. Return to the affected run and follow its supported recovery or admission procedure.

## Usage and budgets

Usage brings together observations and accounting, but these are not all the same kind of number. Read the unit, scope, coverage and source beside a value.

### Observations and charges

**Reported usage** includes token counts, model attribution and measurements supplied by an agent, adapter or host. These explain what was observed. **Verified accounting** follows the configured evidence and settlement rules for charges. A reported token count is not automatically a settled bill.

A **reservation** holds allowance for admitted work. A **charge** records usage under the accounting contract. An unresolved reservation can remain after a local worker stops because the external outcome is not settled yet.

Attempt reports can be corrected or replaced with a later absolute observation. That does not mean every reported snapshot should be added together. Read contributor and correction history rather than manually summing every visible number.

### Scope matters

A workflow limit bounds that workflow. An instance budget may cover many workspaces and tenants. A Runs usage cohort describes only its selected readable runs. Costs in different denominations or incomplete coverage should not be presented as one certain total.

Microunits express the host's configured denomination. They do not universally mean a particular currency, token price or recurring monthly allowance. The demo's synthetic usage is not a provider invoice.

### Budget changes

When your host offers **Change budget**, the reviewed setting affects the instance. A zero ceiling and a disabled budget are different: zero can still allow genuinely free work when reservations and charges permit it; disabling enforcement bypasses applicable budget checks for new admissions. Existing evidence remains.

Raising a budget does not resume every stopped workflow or raise its own limits. Lowering it does not reverse charges already incurred. Re-enabling enforcement after unaccounted work can refuse new admissions until the accounting situation is addressed.

Use the run's exact attempt, contributor records and available receipt links when explaining a charge. API telemetry is operational monitoring of calls; it is not financial accounting.

## Scheduled runs and cron jobs

Loom has two different scheduling screens. Use the one that matches your intention.

| You want to… | Use |
| --- | --- |
| Retry an existing operation later after retry safety is established | A delayed retry, listed in **Scheduled runs** |
| Start a fresh workflow on a recurring cadence | A recurring schedule in **Cron jobs** |

### Delayed retry

A delayed retry belongs to an existing workflow and its recovery decision. Review the exact due time and target. The pending schedule can be inspected or cancelled using the supported action before activation. The due time makes it eligible; capacity, policy and current authority still matter.

### Recurring work

Choose an approved workflow template, input and cadence. New recurring schedules are created paused. Review the schedule and explicitly resume it when ready. **Trigger now** can create a manual occurrence without changing the automatic cadence.

Fixed intervals measure elapsed time in UTC. Cron expressions describe matching calendar times in a selected IANA timezone. An interval of 24 hours and “every day at 09:00 Europe/Paris” behave differently when daylight saving changes the clock.

![A UTC interval measures elapsed time. A local-time cron schedule follows calendar rules, with skipped nonexistent times and two distinct occurrences for repeated times.](scheduling.svg)

### Timezones, missed slots and overlap

Start, next-due and history instants are shown in UTC; the cadence identifies its timezone. A local time skipped by a clock change has no occurrence. A repeated local time has two distinct UTC occurrences. The overlap policy can still prevent a second run while the first remains unresolved.

After an outage or pause, **coalesce** considers the latest due slot and counts older slots as missed. **Skip if too late** also skips the latest slot when it exceeds the allowed grace. Neither replays every missed minute as a burst of work.

**Allow overlap** permits concurrent occurrences subject to other limits. **Forbid overlap** prevents another occurrence while the preceding one remains unresolved. Pausing a schedule does not cancel runs it already created.

Timing and template contents are immutable in a saved schedule. To change them, pause the old schedule and create a reviewed replacement. Existing timezone schedules keep their saved rule snapshot through application updates; a changed future timezone rule requires a reviewed replacement if you want to adopt it.

Follow occurrence history to the actual run. “Accepted” records submission, not successful workflow completion.

## Webhooks and incoming events

A webhook allows an external application to ask Loom to start an approved workflow when a particular event arrives. For example, a confirmed requirement could start a product-brief workflow.

The endpoint is connected to an approved template and event type. In the included host, creation leaves it disabled so an owner can review the mapping and arrange credentials before enabling delivery.

### Set up the connection

1. Choose the intended workspace and an approved workflow template.
2. Create the webhook with its name, event type and required reason.
3. Inspect the owner's credential instructions and configure the sending application.
4. Review and enable the endpoint.
5. Send an appropriate test event from that integration, then inspect the delivery record and linked run.

The built-in example signs requests and checks their timestamp. Credential material belongs in the sending application's protected configuration, not in workflow input, copied screenshots or shared guide links.

### Delivery versus execution

The incoming event has a stable identity. A repeated delivery of the same event and payload recovers the same submission; changing the payload under the same identity is rejected. A delivery acknowledgment is not the workflow's final result.

Use **Recent deliveries** to see what the endpoint recorded and open the actual run. If a sender lost the response, it should preserve the original event identity rather than create a new event solely to work around the timeout.

Disabling the endpoint prevents subsequent deliveries. It does not cancel workflows already submitted. Webhooks here are incoming triggers, not an outgoing email or notification service.

## Sessions and events

A session is a correlation label supplied by the host to connect related runs. It can represent a conversation, product request or other meaningful grouping.

For example, one customer conversation might create a research run, a drafting run and a follow-up review run. Sessions helps you find them together. It does not merge their execution, make them share approvals or automatically cancel them as a group.

Membership does not grant permission. Each run is still checked under current access. A child workflow or scheduled occurrence does not automatically inherit every correlation label; the host's explicit contract determines what is attached.

### Events are a navigation aid

The Events screen searches retained lifecycle metadata and links to the event's place in run history. Use it when you know something changed—such as a decision or a failure—but need to locate the corresponding run.

Event retention can remove older entries from the visible window while other retained records remain. A missing event is not proof that a command never happened. Follow command receipts, attempt evidence and available history when reconstructing an outcome.

If a page says its cursor expired or the underlying results changed, refresh to obtain a current view. Do not assume an old bookmark or page number still identifies the same slice of a changing collection.

## Loops, signals and child workflows

Some workflows need more than a straight line. Loom can express bounded repetition, waits for an external input and nested work. These are authored into trusted workflow definitions; the dashboard helps you inspect them.

### Loops

A loop repeats a bounded piece of work according to the definition's rules. A draft/check cycle might try another candidate after a failed check. Iterations and attempts remain distinguishable, and the workflow's limits still apply.

Repeated work can produce new output and new charges. Check whether the latest iteration actually improved the candidate. Native repair guards can retain progress evidence and stop repeated candidates or unchanged progress instead of treating unlimited retries as a plan.

### Signals

A named signal supplies expected input to a waiting workflow. For example, a workflow might wait for a required business fact from another system. This is different from a person approving a candidate at a gate.

The signal name, payload, identity and current revision matter. Sending the same real-world fact twice should follow the application's stable command identity rules. A signal does not bypass authorization, satisfy unrelated approval gates or make an arbitrary suspended operation safe to repeat.

### Children and delegation

A native child step starts a workflow as part of a defined parent/child execution contract. Its completion, cancellation and budgets follow that contract. Open the child's own run to understand its detailed work.

Loom also supports independently submitted runs with a parent-attempt link for evidence and navigation. That link alone does not propagate cancellation, retries or costs to the parent. Read which relationship the application actually created.

This distinction matters in multi-agent applications: seeing several linked agent runs does not automatically mean they form one shared approval or accounting boundary.

## Settings and access

Settings keeps the information and controls for the selected workspace close at hand. Its section menu lets you bookmark a particular topic.

| Section | What you can expect |
| --- | --- |
| General | Workspace display name, host-assigned identity and available editing |
| Appearance | Browser-local theme and desktop navigation preferences |
| Members & access | Access information and a link to the host-supported organization controls |
| Integrations | Links to available webhook and integration surfaces |
| Execution & limits | Links to worker, sandbox, capacity and usage controls with their scope stated |
| Data & retention | The host's declared retention/redaction behavior and a link to Storage |
| Change history | Recent administration records the host makes visible to you |

The demo supports viewer, operator and owner membership. Viewers inspect; operators may submit and control permitted work; owners also manage membership, webhooks and relevant limits. Other hosts define their own policy. A role name is a useful summary, while the actual action is checked again when requested.

### Changes require review

For a workspace or membership change, read the target and requested revision, supply the reason and review before confirmation. The demo prevents removal of the final owner. Adding a member grants access to an existing actor identity; it does not create a login or send an invitation email.

Appearance settings are different. They affect this browser immediately and persist when browser storage is available. They do not change someone else's theme or deployment configuration.

Some sections describe a host-owned setting or link to its owning screen. A description is not an editable control. Notification delivery, a complete identity provider and arbitrary provider credential management are not automatically supplied by this Settings page.

## Storage and retention

Different records have different lifetimes. A short activity or event window does not imply that workflow receipts, financial evidence or downloaded artifacts are retained for the same period.

The Storage screen exposes the host's supported lifecycle controls to authorized operators. Ordinary reviewers usually need to understand availability and history, rather than operate these controls themselves.

Start with the storage totals, retained usage, archives and historical imports. Each total states whether it covers the account or the selected workspace. **Service operations** shows admission, recovery and namespace status, followed by controls that require review before confirmation. **Inspect service reports** expands the underlying budget, capacity, worker and attention reports when you need more detail.

| Concept | Meaning |
| --- | --- |
| Archive | A verified representation of retained workflow data under the lifecycle contract |
| Prune | Explicit removal of eligible retained data after the required checks |
| Retention quota | A configured allowance for retained history in a defined account/scope |
| Historical accounting | Financial evidence preserved separately from active workflow rows |
| Restore | A controlled recovery of an earlier state with external effects reconciled |
| Namespace retirement | A permanent administrative closeout of a namespace under its retirement rules |

### Archival is not a universal backup

Loom's database does not contain every external object. A report download, Git worktree, remote receiver receipt or sandbox artifact may live elsewhere. The application operator must preserve the relevant external bytes and verification authority alongside the database.

Before an archive, prune or retirement operation, inspect its preview, affected scope, eligibility and retained references. A quota change does not manufacture missing evidence or make active uncertain work safe to delete.

### Restore needs coordination

An older database can predate an external effect that already happened. Restoring it cannot reverse that effect. Operators must stop conflicting writers, preserve identities and authority, reconcile outcomes, and use the supported recovery procedure before reopening work.

The service also supports controlled drain and credential rotation. Drain prevents new work from entering the relevant service path while allowing the supported closeout procedure; it is not equivalent to instantly cancelling everything.

If you only need to understand why an old artifact or event is unavailable, inspect its availability and retention labels first. Ask the owning operator for recovery options instead of treating a missing download as a reason to restore the whole service.

## A daily operating routine

A short, repeatable routine is more useful than watching every counter.

1. **Confirm your workspace.** Check application/environment labels when moving between deployments.
2. **Read Overview.** Note the time basis and coverage of its measurements. Creation-time cohorts and finish-time history answer different questions.
3. **Open Needs attention.** Find unresolved work across ages and identify who owns each next action.
4. **Inspect important runs.** Read the current step, exact attempt and relevant output before deciding.
5. **Review resource and usage issues.** Compare the affected run with current worker observations, the right limit and accounting coverage.
6. **Act once with a reviewed target.** Observe the command's receipt and the actual resulting state.
7. **Hand over evidence.** Share an authorized deep link, the run/attempt identity, what is known and what remains unresolved.

### Read measurements on their own terms

A success rate over runs created today is different from the number of runs completed today. A finish-time percentile includes the definition's elapsed time, potentially including human waiting. A count of visible active runs is different from instance-wide utilization.

When sharing a chart or summary, include its range, scope and any unknown or incomplete coverage. This makes comparisons useful and prevents a visually empty chart from being mistaken for proof that no work happened.

## Troubleshooting by symptom

| Symptom | First useful check | Next step |
| --- | --- | --- |
| I cannot find a run | Workspace, creation-time filter and current access | Widen the appropriate filter or use its authorized direct link |
| The run is doing nothing | Current step and its recorded reason | Inspect dependencies, approval, signal, admission or worker eligibility |
| The worker is connected but work waits | Operation eligibility, current report and resource limits | Inspect the required operation/version and owning pool or limit |
| My approval was rejected | Candidate/revision and current role | Reload and review the current candidate |
| A timeout occurred | Original command and exact attempt | Inspect the receipt/outcome before issuing new work |
| Retry is unavailable | Verified retry-safety evidence and host support | Ask the operation owner to inspect or fence the original effect |
| A cancellation still shows external work | Observed external outcome and cleanup state | Follow the adapter's inspection/cancellation procedure |
| Usage is blank or incomplete | Measurement coverage and authority | Treat missing values as unknown; ask the host/provider integration owner |
| A file cannot be downloaded | Availability label and current permission | Ask the owning application about retention or restored bytes |
| A recurring run did not appear | Paused state, timezone, due slot, misfire and overlap history | Open the occurrence result, then the linked run if one exists |
| A webhook was delivered twice | Original event identity and payload | Check whether both deliveries refer to the same workflow submission |
| A setting change had no effect on a run | Scope and whether it affects new admissions only | Revisit the existing run's supported continuation or recovery action |
| The page reconnects or looks stale | Connection indicator and host availability | Reconnect and refresh; confirm outcomes before repeating commands |

### What to send when asking for help

Include the application/environment, selected workspace, run link, step/attempt identity, observed status and the action you tried. State whether the problem followed a restart, timeout, role change or external service failure. Include sanitized error details and what you expected to happen.

Do not include provider tokens, database credentials, signing keys, private receipts or raw unredacted transcripts. A useful handover says what is known and what is uncertain; it does not turn an assumption into a fact.

## Glossary

| Term | Meaning and where to learn more |
| --- | --- |
| Admission | Permission and allowance for a new operation to enter execution. [Capacity](#capacity-and-limits) |
| Approval gate | A required decision about a particular candidate and evidence. [Approvals](#approvals-and-decisions) |
| Artifact | A file or object linked to an exact execution. [Evidence](#outputs-and-evidence) |
| Attempt | One recorded execution of a step. [Core records](#workflows-runs-steps-and-attempts) |
| Budget | A configured accounting/admission ceiling. [Usage](#usage-and-budgets) |
| Candidate | The particular result offered for checking, review or acceptance. [Approvals](#approvals-and-decisions) |
| Cohort | The group of runs matching a defined range, scope and filters. [Navigation](#finding-your-way-around) |
| Command | An explicit request to change state, with a stable identity and reviewed target. [Recovery](#recovering-interrupted-work) |
| Coordinator | The owner of durable workflow progress. [Workers](#agents-workers-and-sandboxes) |
| Definition digest | A fingerprint identifying the exact workflow definition content. [Core records](#workflows-runs-steps-and-attempts) |
| Effect | An operation's external consequence, such as a write or billable request. [Recovery](#recovering-interrupted-work) |
| Environment | The deployment label supplied by the application. [Identity](#workspaces-and-identity) |
| Fence | A mechanism that prevents an older execution identity from performing a prohibited later effect. [Recovery](#recovering-interrupted-work) |
| Gate | A workflow decision point. [Approvals](#approvals-and-decisions) |
| Host | The application or service providing your dashboard, account access and integrations. [The big picture](#the-big-picture) |
| Instance | A Loom coordinator namespace with shared controls. [Identity](#workspaces-and-identity) |
| Operation | A registered kind/version of executable work. [Core records](#workflows-runs-steps-and-attempts) |
| Pool | A named resource/admission boundary. [Capacity](#capacity-and-limits) |
| Receipt | Evidence or acknowledgment bound to an exact command or operation. [Evidence](#outputs-and-evidence) |
| Reconciliation | Establishing the original outcome of uncertain work. [Recovery](#recovering-interrupted-work) |
| Reservation | Allowance held for admitted unresolved work. [Usage](#usage-and-budgets) |
| Revision | A record's version used to detect changes since you reviewed it. [Approvals](#approvals-and-decisions) |
| Run | One execution of a workflow definition with particular input. [Core records](#workflows-runs-steps-and-attempts) |
| Sandbox | An execution environment, distinct from a worker or workspace name. [Workers](#agents-workers-and-sandboxes) |
| Scope | The authorized application/account/resource boundary of a record. [Identity](#workspaces-and-identity) |
| Session | Host-supplied correlation between related runs. [Sessions](#sessions-and-events) |
| Signal | Named input expected by a waiting workflow. [Composition](#loops-signals-and-child-workflows) |
| Span | An instrumented observation of execution timing. [Reading a run](#reading-a-run) |
| Workflow | A versioned definition describing steps, relationships, decisions and limits. [Core records](#workflows-runs-steps-and-attempts) |
| Workspace | The host-authorized area selected in the dashboard. [Identity](#workspaces-and-identity) |

Return to [your first run](#your-first-run) whenever you want a small complete example, or use the contents and search to jump directly to the concept in front of you.
