# Loom dashboard concept

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../../README.md) and
> [current status and roadmap](../../../internal/roadmap.md). Original evidence and limits remain below.

**October 1, 2026 · Accepted for implementation October 4, 2026.** One connected operator story,
22 interactive screen compositions, two additional decision states and a mobile
view. This standalone preview uses fictional data and never calls the Loom engine,
a host API, a model, or an external service. The fixture remains isolated; the live implementation is described in the [dashboard guide](../../../dashboard.md).

## Open the design

- [Interactive dashboard](index.html) — opens directly in a browser; no build or server required.
- [Guided user story](index.html#story) — six connected moments with screen links.
- [All mockups](gallery.html) — screenshot gallery with full-resolution image links.
- [Review PDF](loom-dashboard-concept.pdf) — story cover and 25 mockups, 26 landscape pages.
- [Screenshot manifest](screens.json) — routes, titles, captions and image paths.
- [Product implementation audit](../dashboard-product-parity.md) — every preview state mapped to the live product, qualification checks and remaining concept boundaries.
- [Hatchet and agentic AI coverage review](../hatchet-agentic-coverage-2026-10-01.md) — researched gaps and the next UI slices; this pack is not complete feature parity.

The supplied Hatchet screenshot informs the grouped operational navigation.
The sibling Lys screenshot gallery and Lydian `/preview` qualification document
inform the connected story and inspectable interaction approach. No current
competitor feature or performance comparison is asserted.

## The user story

As **Maya, Orbit’s platform operator**, I want to understand why an agentic workflow
is waiting, inspect its exact candidate and record a scoped approval, so that
**Lydian can accept the right test suite with an auditable outcome**.

Lydian supplies confirmed invitation requirements `req_42`. Loom coordinates
authoring, candidate validation, review and host acceptance. The candidate contains
twelve checks, including the confirmed seven-day expiry policy. Lydian owns the
requirements and acceptance; the authoring agent cannot approve its own work.

1. Open **Overview → Open inbox**. Maya sees an approval, an uncertain external
   outcome and a capacity wait, each with a distinct next action.
2. Choose **Review candidate** on the Lydian card. The graph shows completed
   authoring/validation, the open review gate, and host acceptance still ahead.
3. Inspect graph steps, Timeline and Logs. The attempt’s execution time is separate
   from the open approval wait. The retained logs identify their exact attempt.
4. Open **Output**. Read the candidate excerpt, inspect confirmed requirements and
   download the fictional evidence summary.
5. In **Decisions**, choose **Approve candidate → Confirm approval**. The dialog
   names `run_8f2a`, candidate `c7e91b`, revision `17` and requirements `req_42`.
   Receipt `dec_0042` records approval; host acceptance remains pending.
6. Choose **Simulate host acceptance**. Only now does the preview show completion.
   **View run history** exposes the separate `host_rcpt_021` acceptance receipt.

Start the walkthrough from the story screen or reload to reset all fixture state.
No action in the preview grants authority, dispatches work or sends a message.

## Screen inventory

| Area | Screens | Design purpose |
| --- | --- | --- |
| Orient | Overview, Needs attention | Summarize activity and make waiting actionable |
| Investigate | Runs, Execution graph, Timeline, Logs, Output, Decisions | Preserve run and candidate context across evidence |
| Recover | Outcome recovery | Inspect a lost acknowledgement without repeating its effect |
| Connect | Sessions, Events | Relate work and trace decisions |
| Configure | Workflows, Cron jobs, Scheduled runs, Webhooks | Separate definitions, recurring triggers, delayed retries and host events |
| Operate | Workers, Sandboxes, Capacity and limits, Usage | Explain execution eligibility and distinguish measured usage from accounting |
| Administer | General settings, Organization | Make instance ownership and access understandable |
| Explain | User story | Provide a guided path through the design |

The gallery also captures the approval confirmation, verified acceptance and a
390px mobile Runs view. Logs remain attached to a selected attempt; the sidebar’s
Events screen provides a proposed cross-run discovery surface. Hatchet’s managed
compute reference becomes **Sandboxes**, explicitly supplied and managed by the
host. **Capacity and limits** combines capacity evidence with a clearly proposed
rate-policy view.

## Visual and interaction direction

Retain Loom’s graphite foundation (`#0b0e15`, `#11151e`) and lavender family.
Use a 226px persistent sidebar, a compact environment header, restrained cards,
readable tables and horizontal run-detail tabs. Lavender indicates selection;
amber indicates a decision or wait; mint indicates verified success; rose indicates
failure or uncertainty. Status text accompanies color.

The overview is an intentionally new entry-point proposal relative to the accepted
Runs-first navigation. The graph remains central to investigation, with the
selected-step inspector and durable history below it. Global navigation and
run-detail tabs stay visually distinct. Code remains code-owned, not an implied
drag-and-drop deployment editor.

On mobile, navigation becomes a drawer, cards stack, and graphs/tables scroll
within their panels. Keyboard users can open search with Ctrl/Cmd+K, escape dialogs,
follow a skip link and see focus outlines. Font assets are bundled with their OFL
license; loading the preview requires no font service or network access.

## Existing foundations and proposals

The [current dashboard guide](../../../dashboard.md) remains authoritative for
shipped behavior. This concept reuses its semantics for runs, attempts, attention,
candidate decisions, outcome inspection, host-owned artifacts, sessions, workflow
catalogs, schedules, executor observations, capacity and accounting.

The following were **design proposals in this static artifact**. Live delivery now includes overview, grouped navigation, cross-run events, delayed retries, UTC cron and host-backed administration; the static files remain fictional:

- Overview as the default entry point and a broader grouped sidebar.
- Global cross-run Events discovery and command-palette screen search.
- A standalone Scheduled runs presentation for exact delayed retries.
- Cron expressions and calendar schedules. The live implementation now supports numeric five-field UTC expressions as well as fixed intervals.
- Standalone Usage navigation and a broader accounting summary.
- Webhook administration, organization administration and general configuration.
- Rate-policy management and additional resource-summary visualizations.

The accepted [dashboard organization](../agentic-dashboard-organization.md) and
[implementation plan](../dashboard-implementation-plan.md) are not superseded by
this mockup. Any promotion to production needs explicit design acceptance and
the appropriate authorized query/action contracts.

## Preview behavior and limits

The complete story, graph selection, run search/status filters, no-results state,
log search, pause/follow label, keyboard search, review-note dialog, simulated host
acceptance and outcome inspection work locally. The schedule pause confirmation
and webhook toggle change only in-memory fixtures. The evidence JSON download is
a real local download of synthetic data.

Supporting sample runs open an explanation instead of fabricated run details.
Definition, columns, saved views, capacity changes, configuration and invitation
buttons open inspectable concept details; they do not implement those mutations.
Logs are a fixed retained window; “following” does not imply a live connection.
The remaining screens show a fictional snapshot, not a reconciled live aggregate.
Hash routes identify screens; they are not production evidence bookmarks.

Production acceptance must additionally cover stale candidate revisions, revoked
permissions, missing evidence, disconnected subscriptions, duplicate commands,
unknown command durability and unavailable host catalogs. This static preview
does not qualify those engine/authorization behaviors or prove accessibility
conformance. No actual requirements, credentials or customer records are loaded.

## Regenerate and verify

Use the repository’s existing dashboard Playwright dependency. If its expected
browser is unavailable, point `CHROMIUM_PATH` to an installed Chromium binary:

```sh
CHROMIUM_PATH=/path/to/chrome node docs/internal/design/dashboard-concept/build-preview.cjs
```

The script renders all screens, exercises the main story and meaningful alternate
interactions, checks all routes at 1600px and 390px for document overflow, verifies
the downloaded fixture, captures the gallery, checks image loading and print
footer bounds, and exports the PDF. Browser HTTP requests are blocked and recorded;
the check requires no external requests and no browser runtime errors.

[validation.json](validation.json) records the latest checks. Screenshots and the
PDF are review artifacts generated from these source files, not screenshots of the
production Phoenix application.
