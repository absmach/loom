# Loom Dashboard

An optional Phoenix LiveView workflow explorer, embedded in the product that owns
its Loom instance. All engine reads go through the Elixir SDK. The dashboard owns
no scheduler, worker pool, database, endpoint or authentication system.

The dashboard supplies **Overview**, **Runs**, **Run detail**, **Needs attention**, **Sessions**, **Events**, **Scheduled runs**, **Workflows**, **Workers**, **Sandboxes**, **Capacity and limits**, **Usage**, host administration and an opt-in **Schedules** page: URL filters, page cursors,
step graph with pan/zoom, selectable attempt timeline, input/output inspection,
failure details, searchable captured log excerpts, opt-in artifact links, approval candidate/evidence and
ordered event history. Hosts can opt into
approval, cancellation, verified retry/continuation, bulk actions, runtime limits
and recurring schedule controls through the Control API. Existing integrations
remain read-only until they supply the corresponding callbacks described below.

**Sessions** groups conversations/requests only when the host attaches a trusted
`session: %{namespace: ..., id: ...}` to submission and grants native
`:correlate_session` authority. Session identity includes the instance and full
application/tenant/resource scope. Current per-run read permission determines
member rows and counts. Catalog and member pages are bounded, show observation
freshness, and clear stale cursors with a refresh link. Run headers link to their
session, with return context preserved through tabs and reload. No shared execution
state, inherited child membership or cross-run cost totals are inferred. Existing
runs without a declaration stay ungrouped. See the [historical session contract](../../docs/archive/design/dashboard-sessions.md)
and `Loom.sessions/3`. No additional dashboard callback is required.

Runs shows totals across all matching authorized pages and terminal-duration
coverage for an explicit UTC creation range. The initial range is the preceding
24 hours, fixed while polling; **Latest 24 hours** moves it forward to include newer
runs. Search, status and newest-first pagination preserve the range in bookmarks.
Equal creation timestamps use workflow ID as a stable tie-breaker. Oversized ranges
show a request to narrow the time range, never partial totals; controls remain usable. These are
current outcomes of the creation cohort, not completions during the interval.
See the [historical aggregate contract and measured scan costs](../../docs/archive/design/workflow-aggregates.md).

Capacity and limits shows **Execution and local capacity** for the entire matching cohort:
operation/version step states, active local workers, queued local work and waiting
gates. The instance-wide worker limit requires separate native `:observe_capacity`
permission; denial hides that limit while preserving authorized counts. Local
observations have a separate timestamp, and unavailable values show **—**.
Other runs may share the pool, so these counts do not imply available slots.
The **Durable operation reservations** section separately counts held, released
and unadmitted attempts across all readable matching history. Its shared
outstanding-operation limit also requires `:observe_capacity`; Unlimited, zero and
hidden are distinct. `attempt_scan_limit` bounds this projection through the SDK,
with the dashboard using the 10,000-attempt default unless its host explicitly
configures a larger bound. Reservation limit/ownership
errors show unknown totals without clearing the rest of the execution panel.
Reservation counts do not infer remote health; the separate executor inventory
displays host-reported health when available. See the [historical reservation contract](../../docs/archive/design/reservation-observability.md).
Projection limits preserve run totals and offer narrowing the range or filters.
See the [historical execution contract](../../docs/archive/design/execution-observability.md).

When the instance enables event retention, run detail shows where retained history
starts. Expired event URLs recover to the available history with a notice; cursors
ahead of storage also show a reset notice. Subscription expiry refreshes the run
without removing its approval controls. Retention does not erase command receipts
or accounting evidence. See the [historical event contract](../../docs/archive/design/event-history.md).

The [current roadmap](../../docs/internal/roadmap.md) records shipped behavior and
remaining work. Earlier design and UX checkpoints are [archived](../../docs/archive/README.md).

Try the [runnable host](../../examples/dashboard_host/README.md). Current qualification:
Elixir 1.20.2 / OTP 29, Phoenix 1.8.14 and LiveView 1.2.12.

Operators can start with [Using the dashboard](../../docs/dashboard.md). The steps
below are for developers embedding it into an authenticated Phoenix host.

## 1. Add the package and start an instance

For a sibling source checkout:

```elixir
{:loom_dashboard, path: "../loom/packages/loom_dashboard"}
```

For a Git dependency, pin a tested commit:

```elixir
{:loom_dashboard, git: "<your Loom repository URL>", ref: "<commit SHA>",
 subdir: "packages/loom_dashboard"}
```

The complete Git checkout supplies the sibling SDK/core/store packages. These
packages are not published to Hex yet. Start your named `Loom.Instance` using the
[SDK guide](../loom_elixir/README.md). PostgreSQL hosts configure an explicit pool
and run administrative schema migrations before startup, as described there.

For retained cohorts larger than 10,000, trusted host configuration can explicitly
raise collection bounds. Browser parameters cannot set these options:

```elixir
config :loom_dashboard, :collection_options,
  page_size: 50,
  scan_limit: 200_000,
  attempt_scan_limit: 200_000,
  execution_scan_limit: 200_000
```

Defaults remain 20 rows per page and 10,000 workflows, attempts and steps per
collection. Page size accepts 1–100; each scan bound accepts 1–200,000. A larger
bound is an opt-in resource allowance, not a qualified capacity claim. PostgreSQL
collection reads also enforce a 64 MiB payload-transfer ceiling and run in a
short-lived worker with a 256 MiB heap limit and a ten-second deadline. Overflow
returns an error or an unavailable projection, never partial totals. Per-workflow
host authorization still runs on every read.

## 2. Resolve the signed host session

```elixir
defmodule MyApp.LoomDashboardAccess do
  @behaviour Loom.Dashboard

  @impl true
  def resolve(%{"user_token" => token}) do
    # Product-owned lookups: recheck current access on every call.
    with {:ok, actor} <- MyApp.Accounts.current_actor(token),
         {:ok, context} <- MyApp.Workflows.authorized_context(actor) do
      {:ok, %{instance: MyApp.Loom, context: context, title: "My workspace"}}
    else
      _ -> {:error, :forbidden}
    end
  end

  def resolve(_), do: {:error, :forbidden}
end
```

`context` is the native versioned scope/actor envelope accepted by the SDK. The
resolver must perform current host authorization, including revocation checks;
returning a previously cached user from the session alone is insufficient. URL
parameters supply only filters and resource IDs, never actor identity or authority.
Native query authorization also runs for every read and subscription poll. A denied
refresh clears the view's data; access is rechecked at most one second later during
an otherwise idle connection. Previously delivered browser content cannot be recalled.

Mount in the host's authenticated browser pipeline (session, CSRF protection and
root layout). Host `on_mount` hooks may enforce redirects or additional checks:

```elixir
import Loom.Dashboard.Router

scope "/" do
  pipe_through [:browser, :require_authenticated_user]
  loom_dashboard "/loom", resolver: MyApp.LoomDashboardAccess
end
```

The resolver runs on both initial rendering and live navigation. Optional
`on_mount: [...]` hooks run before it; use a distinct `as: :another_dashboard`
when mounting more than once. The host supplies its standard `/live` socket with
signed session connect information and a CSRF-enabled LiveSocket.

Hosts can add an optional action to the Runs header with
`runs_actions: {MyApp.DashboardComponents, :run_actions}`. The function component
receives `assigns.access`, freshly resolved by the dashboard. It appears in All
runs and Metrics, not Usage or individual run pages. The component and its
submission endpoint belong to the host; use a CSRF-protected form and recheck
authorization at the endpoint. Without this option the dashboard adds no creation
action. The example host uses it for **Start a sample run** in Studio.

Two more options take a function component in the same way. `workflow_actions:` is shown
on each card of the Workflows page and also receives `assigns.workflow`. `account:` is
shown in the top bar, for example the person's name and a sign-out button.

When a session has ended, `resolve/1` can return `{:error, {:sign_in, "/sign-in"}}`: an
open page then goes to that path of your host instead of showing a refusal. The
[durable server](../../docs/durable-server.md) uses all of these.

To show [encrypted payloads](../../docs/payload-encryption.md#viewing-encrypted-data-in-the-dashboard)
decrypted, add `codec: [endpoint: "https://codec.example.com", credentials: :include]`:
the browser posts encrypted values to `<endpoint>/decode` and shows the answers;
Loom never sees keys or plaintext. The endpoint must be HTTPS (or loopback HTTP);
`credentials: :include` sends the browser's cookies to it. If the host sets a
Content-Security-Policy, allow the endpoint's origin in `connect-src`. Users can
also set their own endpoint under Settings › Appearance, kept in their browser.

## 3. Serve the packaged assets

Add before your router in the host endpoint:

```elixir
plug Plug.Static,
  at: "/loom-assets",
  from: {:loom_dashboard, "priv/static"},
  only: ~w(v1)
```

Include the compiled stylesheet in the host root layout:

```heex
<link rel="stylesheet" href="/loom-assets/v1/dashboard.css" />
<link rel="icon" type="image/svg+xml" href="/loom-assets/v1/favicon.svg" />
```

Register the dashboard hooks in the host's existing LiveSocket client. A browser module
can import the served hook directly:

```javascript
import { LoomGraph, LoomActivity, LoomRun, LoomRuns, LoomShell } from "/loom-assets/v1/hooks.js";
const liveSocket = new LiveSocket("/live", Socket, {
  params: { _csrf_token: csrfToken },
  hooks: { ...existingHooks, LoomGraph, LoomActivity, LoomRun, LoomRuns, LoomShell }
});
liveSocket.connect();
```

If using a bundler, resolve that same `priv/static/v1/hooks.js` from the dependency
checkout, or keep the URL import external. This package deliberately does not ship a
second Phoenix/LiveView client; the host uses the client matching its own dependency.
The example includes a prebuilt host bundle. CSS is scoped below `.loom-dashboard`
and contains no global reset. The host can override its CSS variables. No host
Tailwind configuration or package asset rebuild is needed for release deployment.
The graph uses SVG plus small JS hooks; all reads and page rendering remain LiveView.
`LoomActivity` follows the bottom of the activity window while following is enabled.
Register all five hooks when upgrading. `LoomRun` handles mobile pane focus, preserved activity scroll positions, unread run updates and legacy evidence
fragments. It also returns mobile focus to the selected timeline row. Run navigation
and evidence remain server-rendered.

`LoomShell` provides persistent sidebar collapse, a scrollable navigation region,
keyboard-accessible mobile navigation, and a light/dark theme switch in the top bar.
The default dark theme retains the original charcoal and lavender palette; light
mode pairs cool surfaces with Loom's lavender accents. The selected theme stays in
browser storage (`loom:theme`) across navigation and reloads. With unavailable
storage, switching still works for the current page. Shell preferences do not
change workspace access or host document styles.

### Runs preferences

`LoomRuns` provides up to ten named browser-local views and a copy-link action. Only `view`, `q`, `status`, `from`, `to`
and `columns` are stored. The storage namespace includes origin/base path and an
opaque digest of instance, authorized scope and actor ID; authority references,
commands, receipts and run data are excluded. Applying a preference re-enters
normal server validation and does not grant access. Views are never auto-applied.

The optional `run_columns(access)` resolver callback can narrow the public summary
column chooser. Return a list of string IDs from `version`, `elapsed`, `created`,
`updated`, `finished`, `policy`, `revision`, `deadline`. No callback offers all of
these; invalid values or callback failures offer none. Workflow/run identity and
status remain visible. This is a presentation policy, not field-level SDK access
control. Arbitrary host metadata needs a separate public projection contract.

```elixir
@impl true
def run_columns(_access), do: ["version", "elapsed", "created", "updated"]
```

The `columns` URL field uses a canonical comma-separated list; `none` means no
optional columns. Saved/copied configurations omit page cursors and receipts.
Normal detail/back navigation retains the originating page and columns.

All-runs polling keeps existing positions and updates matching summaries. Runs
outside the latest bounded page become content-free placeholders; new page
membership and its cursor are adopted on explicit refresh. Fixed UTC ranges stay
fixed. Unconfirmed bulk selections recheck public reads, revision and eligibility;
prepared commands retain their frozen targets. No new engine query is required.

## 4. Opt into operator actions

The existing session resolver can implement two optional callbacks:

```elixir
@impl true
def actions(%{context: context}, snapshot) do
  MyApp.WorkflowPolicy.allowed_actions(context, snapshot)
  # A subset of [:approve, :reject, :cancel, :pause, :unpause, :rewind, :reconcile,
  # :cancel_effect], based on current permissions.
end

@impl true
def authorize_action(:cancel, %{context: context}, command) do
  MyApp.WorkflowPolicy.authorize_cancel(context, command) # :ok or {:error, reason}
end

def authorize_action(decision, %{context: context}, command)
    when decision in [:approve, :reject] do
  # Check current authority and record the exact decision idempotently using
  # command.command_id. The host owns this durable receipt.
  with {:ok, receipt} <- MyApp.Decisions.record(context, command) do
    {:ok, receipt.reference}
  end
end
```

These functions are synchronous and must return promptly. `actions/2` provides
capability hints, not authorization. `authorize_action/3` authorizes a server-built
command; it must not dispatch it. Gate commands arrive without `receipt_ref`; the
host must return a reference bound to the actor/scope, command ID, revision, gate,
candidate, evidence, policy and decision. A receipt is an opaque reference, never
a bearer credential. The native `Loom.Authorization` policy independently verifies
current authority and the receipt on `:gate_decision`; it also checks `:cancel`.

The operator selects an action, reviews its confirmation, then submits. Cancellation
requires a reason. Candidate and revision are frozen from the reviewed snapshot;
auto-refresh does not replace the pending decision with a newer candidate. Browser
parameters cannot supply the actor, instance, target, receipt or command ID.
Session resolution, read permission and action capabilities are rechecked at
confirmation. Native authorization and revision checks remain authoritative.

An ambiguous SDK response retains the prepared command while the view remains
available, so a retry reuses its ID and receipt. A lost view is recovered by querying
the engine; there is no browser-owned durable command queue. Double submission
after success performs no further mutation. Accepted decisions and cancellation
requests appear in native events with actor, command, revision and binding/reason
details. Native state/event/command receipts commit atomically.

To enable **Check outcome**, offer `:reconcile` and implement
`authorize_action(:reconcile, access, command)` returning `:ok` for current permission.
The operation must implement `Loom.Operation.inspect/2`; native policy independently
checks `:reconcile` and `:reconcile_complete`. The action binds to the exact selected
attempt and reviewed revision. It starts a bounded host lookup, never resubmits work,
and leaves the workflow suspended. The outcome panel shows progress, failure and
verified observations after reconnect. Read-only integrations gain no actions by
upgrading. See [historical outcome inspection](../../docs/archive/design/effect-reconciliation.md).

Remote adapters registered with `dispatch: :submit` add a **Remote submission** panel
to attempt evidence. It distinguishes unconfirmed, acknowledged and recovered work;
opaque remote references and receipt IDs remain private. The displayed confirmation
is historical evidence; **Check outcome** requests a fresh observation. No polling,
resubmission or continuation is implied by an acknowledgement.

To enable **Stop external work**, offer `:cancel_effect` and return `:ok` from
`authorize_action(:cancel_effect, access, command)`. The native engine separately
checks `:cancel_effect` and verifies results with `:cancel_effect_complete`.
Operations must advertise optional `cancel/3` at dispatch. Only uncertain attempts
qualify, in suspended runs or in runs that ended (where settling one releases its
outstanding-operation slot). Confirmation names the exact attempt; request time and
verified outcome remain distinct in the evidence panel. A timeout never proves the
external work stopped. One cancellation request is allowed per attempt; inspect a
lost response with **Check outcome**. Neither action resumes the run. Hosts own the
external effect fence and durable receipt; the dashboard does not certify cleanup.

The loopback demo uses a signature bound to its exact command and context, with a
key generated for that application lifetime. Its automatic operator session and
receipt implementation are fixtures, not a production identity/receipt service.

## 5. Link host-owned artifacts

The session resolver can optionally implement `artifact_links/2`. It receives the
freshly resolved access and an identity bound by a successful native attempt read:

```elixir
@impl true
def artifact_links(access, %{workflow_id: workflow, step_id: step, attempt_id: attempt}) do
  # Query your catalog by instance, authorized scope and the full attempt identity.
  # Apply artifact-specific permissions before returning any labels or links.
  MyApp.Artifacts.dashboard_links(access, workflow, step, attempt)
  # {:ok, [%{label: "Validation report", path: "/workflow-artifacts/opaque-id"}]}
end
```

Return `{:ok, links}` with at most 20 entries, each containing a display
`label` (1–160 UTF-8 bytes). Available entries require a root-relative `path`
(1–2048 UTF-8 bytes); missing `status` defaults to `:available`. Optional `byte_size`
(nonnegative JSON-safe integer) and `sha256` (64 lowercase hex characters) appear
in **File details**. `status: :omitted | :expired | :unavailable` entries must omit
paths and file metadata; they show a state without a download link. See the
[historical availability contract and lifecycle](../../docs/archive/design/artifact-availability.md). The
dashboard rejects external URLs, protocol-relative URLs, backslashes, whitespace,
control characters and fragments; it also checks decoded paths. Malformed or
oversized catalogs, errors and exceptions clear links and show an unavailable
message without host error details. `{:ok, []}` shows an empty state. Omit the
callback to hide the panel. Like the session resolver, this synchronous callback
must return promptly and runs again on each refresh.

Every linked endpoint must resolve the **current host session**, reauthorize
`Loom.attempt/5` for the full workflow/step/attempt identity, and check artifact
ownership and permissions before serving bytes. A saved URL conveys no authority.
Use an authenticated host route; do not return credentials, filesystem paths or
presigned external URLs in the catalog. The host owns download headers, caching,
retention, redaction and any short-lived storage redirect after authorization.
The dashboard never reads files or follows URLs from operation output.

The [example host](../../examples/dashboard_host/lib/dashboard_host/artifact_controller.ex)
serves an attachment with `private, no-store` and fresh native authorization. Its
JSON report contains the selected attempt's available bounded output, with exact
size/checksum metadata and an `X-Content-SHA256` response header. Absent output has
no report; omitted output is explicitly labeled Omitted and has no download link. This is a generated report, not an artifact
store or a way to recover output omitted by the engine's inline limit. Native
operation-result schemas and persistence are unchanged; products own their
catalogs and can link full artifacts stored under their own policies.

## Updates, limits and ownership

- Detail views subscribe through `Loom.Subscription`; notification pages trigger
  fresh queries, then are acknowledged. A one-second refresh also updates lists,
  timing and authorization. Reconnection queries the persisted snapshot/history.
- Closing the view ends its subscription. Execution remains under the host's
  instance supervisor and continues independently.
- List pages contain 20 rows; status/name/run-ID and UTC creation filters apply
  before paging. Totals cover the full authorized matching cohort. Dashboard order
  is newest creation first with workflow-ID tie-breaking; legacy ID-cursor bookmarks
  remain readable.
- History pages contain 12 ordered events. URLs preserve workspace, UTC range,
  filters, cursors, step/attempt selection and activity/log controls. Administrative
  receipt URLs are passive and separate from current settings. Use **Latest 24
  hours** to move the fixed creation window forward, and return to its first page
  to see new rows ahead of the current cursor. Schedule URLs preserve selection,
  occurrence paging and the saved request independently of run filters.
- Results/candidates and log excerpts use the native bounded projection. An omitted
  result shows its digest; the dashboard does not invent an artifact download.
  Unknown timing is shown as `—`; logs are absent unless captured by the worker.
- The step inspector retains its latest-five attempt selector. The optional
  execution Timeline uses `Loom.attempts/4` to discover older retained attempts,
  with 40 rows per page and a shared whole-history time axis. This extra query runs
  only on Execution with Timeline selected. Its opaque `timeline_cursor` survives
  detail links and reloads; changed membership requires **Refresh history**.
  Scan limits and unavailable reads never fall back to incomplete snapshot rows.
  `include_waits: true` pages retained dependency/approval occurrences alongside
  attempts. Step summaries retain separate intervals and gaps; expanding reveals
  independent wait and attempt rows. Retries/repeated waits start expanded, simple
  steps compact. Expand/collapse choices survive live updates. Exact attempt and
  wait links select their recorded evidence; step waits are never attached to an
  arbitrary retry. Admission links are recorded atomically by the engine.
  **Step wait history** shows the current page's wait boundaries and outcomes;
  off-page selection and earlier omitted/unknown history stay explicit. Retention
  is bounded to 64 occurrences per step/kind and 256 archived waits per workflow,
  plus each current wait. Legacy latest-only data remains readable. Open or missing
  boundaries never become estimated durations. Selecting an attempt in Timeline
  additionally reads `Loom.spans/6`: up to 64 explicit instrumented model/tool
  snapshots, nested by recorded parent IDs. Exact `span` links select reported
  endpoints/outcomes; missing finishes stay unknown, and producer times outside
  the engine axis remain unplotted. Adapter-observed CLI intervals are labeled separately from producer-reported
  timestamps. Ordinary activity and child-run relationships are not reconstructed
  into spans. See the [historical span contract](../../docs/archive/design/attempt-spans.md).
  Selecting an attempt reads `Loom.attempt/5` with fresh native authorization.
  Inputs and outputs each have a 16 KiB inline limit; omitted values show a digest.
  Input is the persisted dispatch envelope's input, never reconstructed from the
  current workflow. Older records without it show missing evidence. Logs show at
  most the last 16 KiB of already captured text, with literal case-insensitive
  search over that excerpt only. Line numbers are relative to the excerpt.
  Invalid UTF-8 and unknown redaction status are explicit. Reconnect reads the
  latest retained evidence and preserves the attempt/search URL; this is not a
  streamed log cursor or historical snapshot. Hosts own safe input/output/log
  capture; the inspector does not redact already stored values.
- **Workflow token usage** on run detail sums separate absolute reports across all
  retained attempts, with known sums and explicit unknown/conflicting/pending
  coverage. **Retained token report** follows the selected attempt. These views
  survive rolling activity pruning and remain separate from verified charges;
  see the [historical measurement contract](../../docs/archive/design/attempt-measurements.md).
  **Cache write input** is a separate dimension already included in normalized
  input, never an extra amount to add. Missing fields stay Unknown. On mobile,
  token tables scroll inside their panels and support keyboard arrow keys.
- **Model and tool activity** summarizes optional structured execution metadata
  from the same retained attempt window. Individual token reports preserve unknown
  fields and explicit zero; they are unverified, never summed or priced. Model
  configuration and [historical reported models](../../docs/archive/design/model-attribution.md)
  appear separately. Missing attribution stays Unknown; invocation totals are not
  allocated to individual models. Read revocation and step/attempt changes
  clear the view. See the [historical metadata convention and coverage bounds](../../docs/archive/design/model-activity.md).
- Live activity uses the separate authorized `Loom.activity/6` cursor query on each
  refresh. The view retains at most 64 records, deduplicated by attempt/sequence,
  with text and level filters over that window. Pause freezes the displayed records
  and cursor while authorization and retention metadata keep refreshing. Resume
  reads after that cursor and reports gaps if records were evicted. A remounted view
  reconstructs the retained window; URL filters and pause mode survive, but a
  previously frozen historical window does not. Capture stops after 1024 records
  per attempt and the UI shows that limit. These records are separate from legacy
  captured log excerpts and never expand workflow snapshots. Enable capture with a
  host redactor and `:activity_append` permission; see the [SDK guide](../loom_elixir/README.md#execution-activity).
- Operator actions, instance controls and schedules are separately host opt-in.
  Bulk targets and action revisions stay frozen during review; queries and receipt
  reloads never dispatch commands. The sample launch button belongs to the demo host.
- Atomic PostgreSQL transitions, reconciliation, verified retry, runtime limits and
  recurring timezone scheduling are shipped; see [scheduling](../../docs/scheduling.md).
  Interrupted workflows recover conservatively and may need explicit continuation;
  schedule recovery never restarts an already-created workflow just to repair its
  occurrence acknowledgement.
- Agent/tool evidence views, timezone schedules, archives, identity retirement and
  opt-in coordinator failover are implemented. Their qualification boundaries are
  documented in the [current roadmap](../../docs/internal/roadmap.md). Missing
  evidence and unverified usage remain unknown.

## Develop and check

```sh
mix deps.get
mix test
mix format --check-formatted
npm ci
npm run build
```

Only dashboard development needs Node/Tailwind. Commit the resulting
`priv/static/v1` assets and the example host's compiled client together. The
repository [testing guide](../../docs/internal/testing.md) includes browser and
clean Git consumer/release checks.

The attempt **Operation capacity** panel displays durable held/released/denied
reservations and the finite limit recorded at admission. It explains capacity denial
before dispatch and preserves a held reservation while remote outcomes are unresolved.
The current host-wide count and other scopes' workflows are not exposed. See the
[historical capacity contract](../../docs/archive/design/operation-capacity.md).

Opt-in engine budgets add an **Operation budget** panel with admission reservation,
limits, verified microunits, unknown usage and overruns. **Check usage** reuses host-
authorized `:reconcile` for a terminal attempt with pending usage; it preserves the
accepted result and gate. Hosts without inspection/actions gain no controls. Unknown
usage retains budget even when operation capacity has been released. See the
[historical budget contract](../../docs/archive/design/operation-budgets.md).

### Resume after verified success

A host can explicitly offer `:resume` and authorize it with `:ok`. The engine also
requires native `:resume` authority. Eligible suspended runs show **Resume workflow**
after all dispatched operations have verified successful completion. Confirmation
reviews the workflow revision and remaining steps. Completed outputs/approvals and
the original deadline, budgets and attempt counts remain in force. This action does
not retry previously dispatched work. The continuation panel explains ineligibility.

### Retry after verified safety

Hosts explicitly offer `:retry` and approve confirmation with `:ok`; native retry
authority is independent. **Retry operation** appears only for the exact eligible
attempt identified by `snapshot.continuation.retry`. Confirmation reviews the attempt,
revision and new reservation requirement. Both old and new attempts remain selectable,
with public retry provenance. The original deadline, cumulative limits and prior costs
remain unchanged. The action does not schedule automatic retries.


## Delayed retry controls

Hosts may offer `:schedule_retry` and `:cancel_retry` and authorize their confirmations
with `:ok`. **Retry in 1 minute** freezes the due time, reviewed revision and original
attempt on the server. The schedule panel retains timing, state and a blocked reason
through reload. **Cancel retry schedule** targets the exact saved schedule; if due
activation wins the race, cancellation rejects. Native schedule/retry authority is
checked again when due and through invocation. The new attempt needs its own budget
reservation, and the original deadline and charges remain binding. Existing hosts
receive no new action permissions implicitly.


## Repair evidence

Fixed-DAG repair steps show their native policy, admitted-attempt count, unchanged
progress count, fingerprints and a link to the evidence step. Repeated candidates,
no progress, exhausted bounds or unavailable authority/evidence explain why no next
repair was invoked. Satisfied steps explain that verified source output was carried
forward without an executor call. These views add no operator override or permission.
Source receipts remain private, and disclosure state survives live refreshes.

## Run finishes over time

The UTC range also drives a separate finish-time panel, including readable matching
runs created before the interval. Up to 24 outcome buckets show normalized finishes
per hour, failed share and p95 time from creation to finish. **Inspect time buckets**
provides exact boundaries/counts and mean/p50/p95 with known/unknown duration coverage;
its disclosure state survives live refreshes. Missing finish timestamps have explicit
coverage notices, and failed queries show unavailable totals.

These are current retained terminal outcomes; retries can change prior buckets.
The finish query has its own snapshot time and is independent of the creation cohort,
reservations and local worker observations. See the
[original finish-time design](../../docs/archive/design/finish-time-observability.md).

## Remote executor observations

Workers is an independently authorized view
of the host's `Loom.ExecutorInventory` provider. It shows current and last-reported
health, freshness, observation time and optional reported activity/limit. Workflow
search/status/time filters do not filter inventory. Stale or missing evidence shows
unknown current health/capacity, and denied/unavailable/invalid/empty reports have
separate states. Refresh/reconnect reauthorize and remove revoked rows.

Hosts must grant collection/per-executor visibility separately from workflow reads
and local capacity visibility. Executor limits may be shared across scopes; visible
activity cannot establish free capacity or prove an operation stopped. See the
[historical inventory contract](../../docs/archive/design/executor-inventory.md).

## Creation-cohort usage

`Loom.list/3` and `Loom.aggregate/3` accept `include_usage: true`. The dashboard's
Runs page displays this **Usage** panel automatically. Effective verified charges
include accounting corrections and all retained attempts, including failures and
superseded retries. Reservations stay separate; a total remains unknown until every
stored attempt has accounted usage or was released/denied before dispatch.
The workflow creation range selects the cohort; these are current charges, not
spending during that interval. Existing list/read permissions apply, and bounded
refusals preserve run totals. See the [historical usage contract](../../docs/archive/design/usage-observability.md)
for coverage, integer limits, recovery and measurements.

## Instance API telemetry

Capacity and limits shows **API telemetry** when reading the instance's telemetry status. Hosts
opt in with `telemetry: true` and grant the separate native `:observe_telemetry`
permission only to identities allowed to see instance-wide counters across scopes.
The expandable table shows call outcomes and mean API latency since startup,
independently of run filters or the selected interval. It preserves its open state
while polling and clears revoked/unavailable observations. These counters describe
API replies, not completed workflows, persisted billing or physical worker health.
The package mounts no scrape route; the runnable host demonstrates an authorized
Prometheus endpoint. See the [historical contract](../../docs/archive/design/api-telemetry.md).

## Optional workspace and instance navigation

Implement `navigation/1` and `resolve_target/2` together on your resolver to show a
Workspace selector. Return only currently visible host-owned IDs/labels and a
visible default from `navigation/1`. Recheck membership in `resolve_target/2` and
return its trusted instance, native context and title. The optional `workspace`
query parameter selects an opaque catalog key; it never supplies native authority.
Catalogs are bounded to 50 unique entries. Existing `resolve/1`-only integrations
remain supported without a selector.

Workspace selection survives filters, pagination, run/attempt links and reconnect.
Switching returns to Runs and clears selections and pending actions. Catalogs and
resolutions are checked on every refresh and action; revoked/unknown targets fail
closed. Artifact endpoints must independently resolve the current selector/session
and enforce native attempt plus artifact permission before serving bytes.
See the [historical contract and host integration guidance](../../docs/archive/design/host-scoped-navigation.md).

## Bulk cancellation

The Runs list can select up to 20 exact run revisions across pages and filters.
Operators review the complete selection and supply a reason before cancellation.
Add these callbacks to opt in, alongside existing per-run `:cancel` hints:

```elixir
def bulk_actions(access) do
  if MyApp.WorkflowPolicy.bulk_cancel_allowed?(access.context), do: [:cancel], else: []
end

def authorize_action(:bulk_cancel, %{context: context}, command) do
  MyApp.WorkflowPolicy.authorize_bulk_cancellation(context, command)
end
```

Return `:ok` only when the whole frozen decision is authorized. The callback runs
before dispatch and again in its worker; it must return promptly and be idempotent
for the command ID. Native policies must also grant `:bulk_cancel`, per-run
`:cancel`, `:read_bulk` and appropriate workflow reads. Existing integrations do
not acquire bulk controls automatically.

A single asynchronous task per connected view keeps the dashboard responsive.
Per-run results distinguish accepted, rejected, pending and withheld outcomes.
Accepted means cancellation was requested; external effects may still need
reconciliation. Stale runs are rejected individually rather than silently using a
new revision. Filtering does not alter the reviewed command.

A `batch` URL parameter bookmarks saved outcomes in the current workspace. Reload
and reconnect only read them. **Continue this batch** explicitly resubmits pending
items with the original identity, reason and targets, after fresh authorization.
Completed items do not need to offer cancellation again. Closing the panel keeps
the durable receipt. Unconfirmed selection is lost on reload or workspace change;
the confirmation form never auto-submits through form recovery. Switching workspace
stops the local worker but cannot undo commands already committed by the engine.
See the [historical bulk contract](../../docs/archive/design/bulk-cancellation.md) for limits,
recovery, authorization and retention semantics.

## Act on every matching run

Returning `:cancel`, `:pause` or `:unpause` from `bulk_actions/1` also offers
**Cancel / Pause / Unpause all matching** on the Runs list. It previews what the
list's current filters (creation range, text search, status) select: how many
runs match, how many the operation applies to, and the first ones. After a
required reason it sends one `Loom.bulk_select/3` batch of the newest 100. Implement
`authorize_action(:bulk_select, access, command)` (the command has `operation`,
`selection` and `reason`) to return `:ok`; native policy must grant `:bulk_select`,
and each run's own command is authorized as usual. A batch that ran out of time
shows **Continue the batch**, which resends the same command.

## Bulk retries

Return `:retry` from `bulk_actions/1` (alone or alongside `:cancel`), offer the
per-run `:retry` hint, and implement `authorize_action(:bulk_retry, access, command)`
to return `:ok` for the whole reviewed command. Native policy must independently
grant `:bulk_retry`, `:retry`, `:read_bulk` and workflow/attempt reads. Cancellation
opt-in alone does not enable retries.

**Retry verified attempts** selects suspended runs with a verified safe retry.
Preview shows each exact workflow revision, step and original attempt before a
required reason and confirmation. Checking the outcome on a run may make it
eligible; pending retry schedules and unverified attempts remain unselectable.
Changing operation clears unconfirmed selection. Filtering preserves it, and
stale revisions are rejected individually without replacing the reviewed attempt.

Saved links render either cancellation or retry receipts according to their native
`operation`. Accepted retry means admission, not dispatch or success. Reload and
reconnect are read-only; **Continue this batch** rechecks authority and preserves
the original operation, targets and reason. A host without retry opt-in can still
inspect an authorized retry receipt but cannot continue it. See the
[historical bulk retry contract](../../docs/archive/design/bulk-retry.md) for bounds and recovery.


## Instance-wide local worker controls

Opt in separately from workflow and bulk actions:

```elixir
def capacity_actions(access) do
  if MyApp.InstancePolicy.admin?(access), do: [:set_capacity], else: []
end

def authorize_action(:set_capacity, access, command) do
  MyApp.InstancePolicy.authorize_capacity(access, command)
end
```

The authorization callback returns `:ok` only for current instance administrators.
It receives the complete server-built command and must return promptly, without
submitting it. Native `:observe_capacity` and `:manage_capacity` remain required.
This shared ceiling affects every tenant/workspace using that instance; ordinary
workflow permissions are insufficient. Legacy integrations gain no controls.

On Runs, **Local worker capacity → Change limit** freezes the current revision.
Enter a limit (0..1024) and reason, review the exact instance/revision and old/new
limits, then confirm. Zero pauses new local worker starts; active work continues.
A positive limit allows eligible queued work, subject to existing rules. This does
not resume suspended workflows or change admission, deadlines, budgets or remote work.

Dispatch runs outside the LiveView, rechecks current host binding and permission,
and rejects stale revisions without automatically replacing the preview. Filters
preserve a draft; workspace/session/instance changes, leaving Runs and remounts
clear it. A `capacity` bookmark reads the creator's scoped receipt and never sends
a command. Historical receipts are distinct from the current limit. An interrupted
request can be explicitly retried only while its exact command remains in the
current session; reconnects cannot reconstruct it. Closing the request does not
remove its receipt or undo the setting. See the
[historical runtime capacity contract](../../docs/archive/design/runtime-capacity.md#dashboard-contract).


## Instance-wide operation admission controls

Opt in separately from worker and workflow actions:

```elixir
def outstanding_capacity_actions(access) do
  if MyApp.InstancePolicy.admin?(access), do: [:set_outstanding_capacity], else: []
end

def authorize_action(:set_outstanding_capacity, access, command) do
  MyApp.InstancePolicy.authorize_admission(access, command)
end
```

Return `:ok` only for a current instance administrator. Native
`:manage_outstanding_capacity` and `:observe_capacity` are also required. Existing
worker or bulk opt-in does not grant this capability; the ceiling is shared by all
workspaces and tenants in the instance.

On Runs, **Outstanding operation capacity → Change admission limit** offers
**Finite limit** (0..1,000,000) and explicit **Unlimited**. Enter a reason, review the
frozen instance/revision and old/new limit, then confirm. Zero refuses newly ready
operations; submission stays open and existing queued/active reservations survive.
Lowering below held reservations blocks new admissions until enough are released.
Reopening does not retry denied work or resume suspended workflows. Worker slots,
deadlines and budgets remain independent.

Dispatch checks current host and native authority asynchronously. Stale previews
reject without retargeting. Fields survive live updates and filters; workspace or
access changes clear drafts. The `outstanding` URL reads a saved creator/scoped
receipt separately from the current limit. Reload and reconnect never reapply it.
An interrupted local request can explicitly retry its identical command while retained
in that session; a bookmark cannot reconstruct it. Worker and admission drafts and
receipt links are independent. See the
[historical dashboard admission contract](../../docs/archive/design/runtime-outstanding-capacity.md#dashboard-contract).


## Instance-wide budget controls

Opt in separately from worker, admission and workflow actions:

```elixir
def budget_actions(access) do
  if MyApp.InstancePolicy.admin?(access), do: [:set_budget], else: []
end

def authorize_action(:set_budget, access, command) do
  MyApp.InstancePolicy.authorize_budget(access, command)
end
```

Return `:ok` only for a current instance administrator, promptly and without
submitting the command. Native `:observe_budget` and `:manage_budget` are required.
This setting affects every workspace and tenant sharing the instance. Legacy hosts
receive no new controls or budget polling without opt-in or a receipt bookmark.

On Runs, **Instance operation budget → Change budget** offers **Finite budget**
(0..9,007,199,254,740,991 microunits) or explicit **Disabled**. Disabled hides the
numeric field; switching back restores its draft value. Enter a reason, review the
frozen instance/revision and old/new setting, then confirm. Microunits use the host's
denomination; this is a cumulative ceiling, not a periodic allowance or token price.

Zero can admit free operations when existing charges and reservations are zero.
Disabled bypasses instance and workflow budget checks and creates no new budget
reservations; older charges and reservations remain, and budgeted work can settle.
Re-enabling can refuse admissions after unaccounted work. Changing accounting mode
also affects existing workflows' continuation compatibility. Raising the ceiling
does not retry failed work, resume workflows or raise their own budget limits.

Dispatch asynchronously checks fresh host/native authority. Stale revisions reject
without changing the reviewed command. Filters preserve fields; workspace/access
changes clear drafts. A `budget` bookmark reads the saved creator/scoped receipt,
separately from the current setting. Reload and reconnect never reapply it. An
uncertain request permits explicit identical retry only while retained locally.
Worker, admission and budget drafts and receipt links are independent. See the
[historical runtime budget dashboard contract](../../docs/archive/design/runtime-budget.md#dashboard-contract).

## Recurring schedule controls

The optional **Cron jobs** page at `<mount>/schedules` manages numeric five-field
cron expressions in a bundled IANA timezone and fixed UTC intervals.
It has its own authorization and does not depend on access to the workflow list.
Legacy hosts neither display its navigation link nor poll schedule APIs.

Implement these optional host callbacks:

```elixir
def schedule_actions(_access),
  do: [:read, :create_schedule, :set_schedule, :trigger_schedule]

def schedule_templates(access) do
  {:ok, [%{id: "approved-report", label: "Weekly report",
    definition: approved_definition(access), input: %{}}]}
end
```

Use `[:read]` for observation only. Writes also require `authorize_action/3` to
accept the exact corresponding command. Supply only templates the current actor
may use: up to 20 unique UTF-8 IDs (1–256 bytes), labels (1–160 bytes), validated
native workflow definitions and input, within a 256 KiB JSON catalog. The callback
must return promptly. No browser-provided definition, scope, actor, revision or
command identity is trusted. Template contents are frozen for review and checked
again against the current host catalog before dispatch. Native schedule-management,
manual-trigger, automatic-creator and normal workflow submission permissions still
apply independently.

**New schedule** asks for an approved template, cron expression and timezone or
whole-second UTC interval, first UTC slot, overlap policy, skip/coalesce policy
and reason. Cron supports numbers, wildcards, ranges, lists and steps through 2199; grace must be less than 60 seconds. It always creates paused. Grace is visible
only for **Skip if too late**. Timing, template and input are immutable afterward.
**Resume schedule**, **Pause schedule** and **Trigger now** show exact reviewed
revisions before asynchronous confirmation. Pausing does not cancel claimed work;
resuming applies the missed-slot policy. Automatic work uses the creating actor;
manual triggers use the current actor. Normal budgets, capacity and deadlines apply.

Saved receipt URLs are passive, actor-bound and scoped to the selected schedule.
A historical receipt never replaces current schedule state. Accepted manual receipts
record durable requests; occurrence history distinguishes pending, accepted, blocked
and skipped submissions and links to authorized runs for actual execution outcomes.
An interrupted caller permits an explicit identical retry only while its command
remains in the current LiveView. Reloading, reconnecting or visiting an unknown
receipt never dispatches work. Workspace changes clear drafts and pending callers.
Catalog and occurrence history pages contain up to 20 entries; latest history follows
new occurrences until an older page is selected. See [Scheduling](../../docs/scheduling.md) for DST rules and retained timezone
snapshots. Editing immutable templates, schedule deletion and receipt expiry are
not exposed by these controls.

## Approval history

Runs with gates also have **Approval history** below the graph. It pages retained
host decisions separately from general events and provides exact `decision` bookmarks,
recorded actor/outcome/fingerprints, current-gate links and surrounding event context.
History is read-only and may be incomplete after event expiry; unavailable bookmarks
never substitute a later decision. Waiting approvals link to the exact latest
completed candidate dependency attempts. See [historical approval navigation](../../docs/archive/design/approval-history.md).

## Inline product evidence

Opt into `attempt_inspection/2` to show structured product evidence below the selected
attempt's output. The callback receives fresh access and the exact authorized target.
Authorize product/artifact access and return a bounded, safe-to-display report:

```elixir
def attempt_inspection(access, target) do
  with :ok <- MyApp.Artifacts.authorize(access, target) do
    {:ok, %{schema_version: 1, target: target, panels: [
      %{id: "evaluation", title: "Evaluation", kind: :checks, items: [
        %{label: "Quality review", status: :unknown, detail: "No evaluation supplied"}
      ]}
    ]}}
  end
end
```

Supported kinds are `:facts`, `:checks`, `:text`, `:diff`. At most six unique panels
and 20 rows per facts/checks panel fit within a 32 KiB JSON report. Text/diff panels
have `text` (at most 16 KiB/400 lines) and `truncated` (boolean). Facts have `items`
of `%{label: text, value: text}`; checks use `%{label: text, status: status, detail: text}`
with `:passed`, `:failed` or `:unknown`. Labels/titles are at most 160 bytes, row values/
details at most 1024; panel IDs are 1–64 ASCII alphanumeric/underscore/hyphen bytes.
Only the declared keys are accepted. All content is escaped; no raw HTML or renderer
module is executed. Empty, partial, unknown and unavailable states remain explicit.

Check panels may add `provenance: nil` or the exact
[historical evaluation provenance map](../../docs/archive/design/evaluation-provenance.md).
The **Evaluation details** disclosure shows the recorded evaluator/version, subject
fingerprint, originating attempt and UTC time. Omitted metadata stays Unknown; do
not replace it with current configuration or the time of inspection. The host owns
the record's meaning and subject binding; displaying a passed check does not approve
the workflow.

Provenance may also contain an optional [historical environment inventory](../../docs/archive/design/evaluation-environment.md):
up to eight entries with string keys `kind`, `name`, `version`, `source`, unique by
kind/name and bounded to 2048 JSON bytes. Kinds are runtime/tool/dependency/image;
sources are observed/declared. Names are nonblank UTF-8 up to 64 bytes and versions
up to 160. Missing/nil/empty inventory displays Unknown. Record it during execution;
inspection must not reconstruct historical versions from the current host.

**Compare evaluations** selects a baseline attempt from this run and compares
recorded check panels across retries or repair steps. The URL pins both attempts;
reload and live updates preserve the selection. Panels match by ID and checks by
unique exact label: keep those identities stable within an evaluator version.
Improvement/regression requires matching recorded evaluator/version and candidate
type. Unknown provenance, ambiguous labels, missing checks and changed evaluators
remain explicit. See [historical comparison semantics and bounds](../../docs/archive/design/evaluation-comparison.md).
Known environment differences also prevent trend claims. Matching inventories are
explicitly partial, and unknown inventory stays visible alongside outcome comparison.
Comparison makes one additional authorized host inspection per refresh while a
baseline is selected. It never reruns an evaluator or grants approval.

Return promptly on each refresh, using immutable cached artifacts for expensive
extraction. Recheck product access on every callback; native attempt permission is
checked both before and after it. Errors, malformed reports or mismatched target
identities clear old evidence. Missing callback hides the section. Disclosures keep
their state across polling; opening or reconnecting never executes a check or action.
Downloads through `artifact_links/2` remain separate.

Loom Code hosts may call `Loom.Code.Inspection.fetch/4` inside their authorized
callback with their trusted repository catalog. The dashboard has no dependency on
Loom Code. See [historical the product inspection contract](../../docs/archive/design/product-inspection.md)
for exact limits, Git behavior, qualification and deferred scope.

Declared children use `Loom.child_runs/6` for the explicitly selected timeline
attempt only (maximum 64 targets, each with fresh read authorization). Child rows
navigate to independent run pages; the header backlink restores exact parent
step/attempt/span selection. No child durations are squeezed into the parent
attempt axis. See [historical child runs](../../docs/archive/design/child-runs.md).

### Needs attention

The sidebar opens `/attention`, an independent inbox across all run creation dates.
It shows approvals, uncertain outcomes, recovery, unconfirmed cleanup, capacity
holds and budget holds from the native `Loom.attention/3` query, with issue age
separate from run age. Type counts and rows include only readable workflows;
polling removes resolved or revoked issues.
Review links retain the workspace and exact step/attempt. Existing approval status
URLs remain run-list filters. Definitions opting into `admission_policy: :suspend`
retain capacity/budget admission holds until explicit authorized resume or guarded
cancellation; raising limits does not resume work. Legacy terminal admission
failures are not reclassified as open issues. See the
[historical attention contract](../../docs/archive/design/dashboard-attention-inbox.md).
Discovery and attempt bounds each cap at 10,000; bound failures
show unavailable data rather than partial totals. Later pages are live keyset
observations; Refresh inbox returns to the first page for newly arriving issues.


## Service resources

Configure the native instance's optional `service_resources` provider to expose
trusted application/environment mappings, a read-only workflow/version registry
and exact Airlock or other sandbox-to-attempt mappings. Implement
`Loom.ServiceResources.snapshot/2` and read it through `Loom.resources/2`.
The [historical service-resource contract](../../docs/archive/design/dashboard-service-resources.md)
describes the bounded schemas, per-resource authorization and timestamp rules.
Use `Loom.Workflow.digest/1` for registry definitions: only currently readable runs
with the exact content digest become links. No definitions or sandbox identities
are inferred from names or existing run history.

Workflows lives at `/workflows`. Separate sidebar pages for Workers, Sandboxes
and Capacity and limits use `/execution?resource_tab=workers|sandboxes|capacity`. Old Runs Execution/receipt
bookmarks redirect with the workspace and cohort intact. Capacity/outstanding
forms exist only on Capacity and limits; budgets remain in Runs → Usage. Host visibility
and control permissions remain independent, and receipt reads never submit work.

Worker inventory can also report `connectivity`, `eligible_operations` (name/version
maps) and `capabilities`. Missing or stale evidence yields unknown current values.
Neither connectivity nor a capability label establishes available slots, sandbox
isolation, egress enforcement or completed cleanup. Production hosts supply their
own cached Airlock/worker observations; the example host has no sandbox mappings
unless the disposable test harness explicitly installs synthetic reports.


## Overview, discovery and administration

The accepted concept is implemented with the graphite/lavender theme, bundled DM
Sans, grouped navigation, responsive drawer and Ctrl/Cmd+K page search. `/overview`
combines a fixed creation cohort, independent finish-time throughput and the
all-dates attention inbox. Health comes from existing host catalogs; verified
usage uses host microunits, never inferred currency prices. Existing Runs bookmarks
at the mount root remain compatible. The example host's `/` and Loom logo open
Overview.

`/events` reads `Loom.event_feed/3`; `/scheduled` reads `Loom.scheduled_runs/3`.
Search/type filters and cursors are bookmarked. Both calls recheck per-run read
permission, bound scans to 10,000 runs/records by default and reject changed
snapshot cursors. Events expose retained audit metadata, not captured log content.
Scheduled runs link to the exact delayed-retry attempt; occurrence history for
recurring workflows remains on Schedules.

`/settings`, `/organization` and `/webhooks` use optional host callbacks:

```elixir
def administration(access, section), do: MyHost.Admin.catalog(access, section)
def administration_command(access, section, command),
  do: MyHost.Admin.apply_reviewed(access, section, command)
```

Catalogs have `entries: [%{id: ..., label: ..., details: [%{label: ..., value: ...}]}]`.
Optional entry `status` and a same-origin `path` supply status and a host link.
Editable catalogs also provide `editable: true`, a nonnegative `revision`, and
`templates: [%{id: ..., label: ..., digest: ...}]` for webhook creation. The digest
must bind both definition and input. Optional `audit` (latest 20) and `deliveries`
(latest 20) provide the history shown by the shipped host.
Set `audit_available: false` and omit restricted audit records when history is not
shared with the current actor; this distinguishes unavailable history from an
empty history. Settings catalogs display their `entries` under Data & retention.
The Settings section menu uses the `settings_tab` URL parameter and preserves the
workspace. Appearance preferences are browser-local; links to access, integrations,
capacity, budget and storage retain the existing authorization and review flows.

The dashboard reviews the action, fields, workspace and revision, generates a
command ID, re-resolves access before confirmation and passes `%{command_id: ...,
expected_revision: ..., fields: ...}` to `administration_command/3`. The host must
validate fields, current membership, revision and template digest, atomically
persist the change and its receipt, and deduplicate command IDs. It must return
`{:ok, receipt}` or `{:error, reason}` without exposing database details. An
unavailable outcome retains the identical command for explicit retry. Reads never
perform edits. Omitted callbacks show an unconfigured state; they never fabricate
members, endpoints or settings. The PostgreSQL example host implements both
callbacks and a signed incoming webhook endpoint.

## Service operations

The Storage page includes reviewed drain, recovery and namespace controls plus
worker, pool, capacity, budget and attention views. A trusted resolver can implement
`service_client(access)` returning `{:ok, %{url: ..., token: ...}}` to use the public
remote client. The token is resolved on every call and never assigned to the socket.
`pool_names` in trusted resolved access selects up to 16 named pools. Embedded hosts
use the SDK. Confirmations re-resolve workspace identity and native authorization;
unknown outcomes preserve the identical command for retry. See the
[operations runbook](../../docs/service-operations.md).


## Built-in user guide

`loom_dashboard/2` also mounts `<mount>/guide` and its allowlisted assets through
that scope's existing browser pipeline. The sidebar opens the full handbook;
**Help for this page** opens a contextual chapter. Both preserve the valid workspace
selector and open in a new tab without submitting commands or changing the current
LiveView state. The guide has no workflow-data queries or host callbacks.

The packaged reader contains the complete handbook, local SVG diagrams, search,
chapter links and print/PDF styling. It works without JavaScript for reading and
navigation and makes no external asset requests. No extra host configuration,
Pandoc installation or separate documentation deployment is required. Source and
build instructions live in [the handbook directory](../../docs/user/README.md).
