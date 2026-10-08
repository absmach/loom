# Dashboard preview implementation audit

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

October 4, 2026. Reference: the accepted [dashboard concept](dashboard-concept/README.md)
and its [25 captured states](dashboard-concept/screens.json). This audit compares
the running PostgreSQL example host with the design, including interactions and
empty states. The concept's fictional values are not production evidence.

## Screen mapping

Paths below use the example host's `/loom` mount. Run links retain the exact run,
step, attempt and workspace; session links retain the namespace and session ID.

| Preview | Product surface | Implementation and evidence |
| --- | --- | --- |
| Overview | `/loom/overview` | Actual cohort summaries, throughput, current resource observations, recent runs and expandable unresolved attention. |
| Needs attention | `/loom/attention` | Four all-age issue summaries, semantic issue badges, featured actionable cards and the complete paginated inbox. Cards select distinct issue kinds from the visible page; counts cover the authorized inbox. |
| Runs | `/loom` | Compact table, search, status/range filters, columns, saved views and bulk review. |
| Run execution | `/loom/runs/:id` | Horizontal graph, selected-step inspector and durable history. Compact inline timing metadata and tinted completed/waiting graph nodes preserve room for evidence. |
| Timeline | Run `tab=execution&execution_view=timeline` | Recorded attempts and waits, zoom, expansion and exact evidence selection. Blue queue, green execution, amber approval and purple model spans match the semantic palette. |
| Logs | Run `tab=logs` | Retained activity for the selected attempt, search, paging and pause/follow. Monospace rows use blue info, amber warning and red error badges; metadata JSON uses the shared syntax renderer. A run without captured activity has an explicit empty state. |
| Output | Run `tab=output` | A result column alongside the execution/evidence package, with host-supplied artifacts, inspection and evaluator results. The demo's real checks replace the concept's fictional twelve checks. |
| Decisions | Run `tab=decisions` | Candidate and policy evidence, reviewed commands, reasons, receipts and revision checks. |
| Outcome recovery | Suspended run execution | Exact attempt outcome inspection, recovery receipts, separate continuation and external cancellation. |
| Sessions | `/loom/sessions`, then a session | Discovery table, session context card, authorized state counts and member runs with return navigation. |
| Events | `/loom/events` | Cross-run retained events, colored event-type badges, search/type filters, stable cursors and exact history links. Empty searches now match all rows instead of raising a binary-pattern error. |
| Workflows | `/loom/workflows` | Three-column library, host descriptions, pinned versions, step/gate counts, real sampled activity, verified run links and expandable definition/schema details. Six explicitly registered demo definitions. |
| Cron jobs | `/loom/schedules` | Current-page summary cards, UTC cron/interval cadence, next due time, creation, review, pause/resume, trigger, occurrences and receipts. |
| Scheduled runs | `/loom/scheduled` | Exact delayed retry discovery, not-before time, state and links; explanations distinguish retries from recurring schedules. |
| Webhooks | `/loom/webhooks` | Two-column integration/contract layout, expandable creation form, delivery-history table (including empty states), host-backed enable/disable review, owner-only credentials, signed delivery, deduplication and retained workflow links. |
| Workers | `/loom/execution?resource_tab=workers` | Summary cards and authorized host inventory. Stale observations remain unknown. |
| Sandboxes | `/loom/execution?resource_tab=sandboxes` | Named resource cards, provider/region, CPU and memory observation table, exact attempt links, freshness and separate cleanup state. Stale measurements are omitted by the native projection. No resources are invented when the host reports none. |
| Capacity and limits | `/loom/execution?resource_tab=capacity` | Three summary cards, native admission-policy table, local-worker and outstanding-operation controls, instance scope, expandable cohort evidence and reviewed mutations. Counts are explicitly scoped to selected runs, not global utilization. See the rate-policy boundary below. |
| Usage | `/loom?view=usage` | Standalone accounting page with four summaries, expandable filters, accounting coverage table/donut, contributing attempts, scope notes and expandable authorized budget controls. Returning to Runs preserves filters and columns. Charts use actual accounting categories, not fictional spend. |
| General settings | `/loom/settings` | Vertical section navigation, readable identity/evidence rows, reviewed workspace name changes and host-owned configuration observations. |
| Organization | `/loom/organization` | Member table, roles and scope, access grants/removal, revision checks, audit history and final-owner protection. |
| User story | [Concept walkthrough](dashboard-concept/index.html#story) | This is the design's explanatory walkthrough, not an operational engine screen. The live journey is exercised by the browser regression from inbox through decision and retained outcome. |
| Approval confirmation | Decisions confirmation | Actual reviewed command with bound identity and reason; stale revisions and duplicate submission are checked. |
| Verified acceptance | Run outcome and receipt evidence | Host evidence is inspected separately from a decision receipt. The product does not provide the concept's simulated-acceptance button. |
| Mobile runs | All live routes at 390px | Drawer navigation, stacked cards, readable forms and local scrolling for dense tables and graphs. |

## Host and concept boundaries

The preview's **rate-policy editor remains a proposal**. Current operational
controls cover local worker capacity, outstanding operations and accounting
budget; they do not implement requests-per-minute or token-rate enforcement.
Likewise, adding a member grants access to an authenticated actor; it does not
send an invitation email. Retention/redaction are reported host configuration.
These differences are explicit in the [dashboard guide](../../dashboard.md).

Workflow activity bars count creation times in the host's bounded, authorized,
exact-definition run sample over the last 24 hours. They are not total workflow
throughput. Description, step count and gate count are optional bounded host
metadata; older providers still work. Missing costs, token measurements, external
resources and acceptance evidence remain unknown or absent.

## Detail and theme review

The shared palette now covers primary actions, graph nodes, timeline spans, issue
and event badges, sandbox lifecycle, member roles, chart legends and accounting
summaries. Panel heading styles preserve status badge colors. Destructive actions remain visually distinct. JSON keys, strings,
numbers, booleans and null values retain separate theme-aware colors in native
evidence, output, candidate/policy evidence, metadata and workflow schemas.

Runs uses compact inline cohort counts; Metrics retains its summary cards. Run
headers use inline timing metadata, Output separates the result and evidence
package, and run Usage groups token and budget evidence into responsive columns.
Expanded forms, schema/JSON panels and local scrolling are included in the audit.

## Repeatable qualification

`scripts/check_dashboard_design.cjs` captures 39 views and expanded states in
desktop dark, desktop light, mobile dark and mobile light: 156 screenshots plus a
gallery and `validation.json`. This includes every run tab, graph/timeline, gate
selection, separate mobile graph/inspector panes, metrics, session detail, workflow schemas, native JSON, decision
evidence, approval confirmation, run token usage, capacity/budget details, saved
view options and organization/webhook/schedule forms. It checks semantic graph
colors, event badges, JSON token colors and copyable content, result/evidence
columns, responsive layouts, document overflow and browser errors. Review the
images as well as the assertions. Use a freshly seeded disposable host: engine
recovery can suspend open gates after a restart.

```sh
LOOM_DASHBOARD_URL=http://127.0.0.1:4116 \
LOOM_SCREENSHOTS=/tmp/loom-dashboard-review \
CHROMIUM_PATH=/path/to/chrome node scripts/check_dashboard_design.cjs
```

The complete product runner provisions its own disposable PostgreSQL project,
runs host/native checks, the shell and design audits, product mutations, the
existing approval/recovery/activity browser regression and restart checks:

```sh
CHROMIUM_PATH=/path/to/chrome python3 scripts/check_dashboard_product.py \
  --output /tmp/loom-dashboard-qualification
```

The runner removes only its own database project. Do not point mutation checks at
a user's persistent preview. SDK resource tests additionally verify optional
metadata bounds, exact native activity timestamps and authorization filtering.
