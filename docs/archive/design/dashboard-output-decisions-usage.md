# UX-07 — Output, decisions and usage investigation

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

Status: complete; qualification recorded in the validation log. UX-07 improves result and decision reading, exposes original/effective charges and adds bounded accounting and token-report drill-downs. The graph, timeline,
step inspector and right-hand history layout remain unchanged.

## Result and decision reading

Output leads with the selected attempt's execution status and host-reported check
observations, then artifacts and the primary text/diff preview. The primary preview
opens automatically; recorded output remains available in a disclosure, opened as
a fallback when neither a usable preview nor an available artifact exists.
Missing checks and unavailable reports remain distinct from zero check failures.
Counts are observations across the bounded report, not a quality acceptance verdict
or proof of complete evaluation coverage. Check provenance and comparison remain
available; partial excerpts, omitted native output and expired artifacts retain
their existing labels and exact-attempt identity.

Decisions names the gate, policy/version, direct candidate dependencies and direct
downstream steps before showing candidate/evidence fingerprints and JSON. Approval
may make downstream work eligible; it does not assert that execution succeeded.
Rejection stops further workflow admission, while previously dispatched effects
may still need review. Confirmations use the same consequence wording. Historical
records retain their original fingerprints and actor; links to current evidence
remain explicitly current rather than claiming historical candidate reconstruction.

## Accounting audit

No new financial total or currency conversion is introduced. Current contracts have different scopes:

- Workflow measurements aggregate the workflow's retained own attempts, bounded at
  10,000, with per-metric coverage. Unknown or pending contributions keep the total
  unknown. Conflicts are a subset of unknown coverage, not an additional population.
  Child runs are not recursively added. Host reports are absolute attempt reports;
  their revision history is already inspectable. Model identity does not allocate
  an attempt's token count among models.
- Runs Usage is an all-pages creation-cohort view. It includes current accounting
  for attempts of matching workflows, even when charges were recorded outside the
  creation interval. It is not spend during that interval. Coverage, reservations,
  unaccounted work and effective verified charges remain separate.
- Attempt budget projection exposes effective usage, original verified usage and
  accepted correction count. The UI now shows original usage and correction count
  when corrected, including an original verified zero. Missing usage stays unknown.
  The denomination is the host's budget microunits, with no inferred currency or
  token-price conversion.
- Native usage corrections preserve original settlement/effect evidence and append
  bounded corrections (32 maximum). Exact-attempt/revision checks and receipt
  identity prevent duplicate charging; effective usage uses the latest accepted
  correction. The public exact-attempt `usage_history` now projects original/effective amounts,
  correction order, actor, command, recorded time and SHA-256 receipt fingerprints.
  Receipt references, receipt bodies and free-form correction reasons remain private.
  This history survives event pruning and does not use retained events as a substitute.

Implementation sources: `loom_measurements.erl`, `loom_budget.erl`,
`loom_usage_correction.erl`, dashboard `AttemptReport`, and the Runs Usage projection.

## Contributor and receipt contracts

`Loom.list/3` and `Loom.aggregate/3` accept `include_usage: true` with
`include_contributors: true`, `contributor_limit` (1–100, default 25), and an opaque
`contributor_cursor`. Each page exposes exact workflow/step/attempt identities,
execution state and public budget values. The existing attempt-scan and response
size bounds still apply; overflow returns unavailability rather than partial totals.

Selection revisions are rechecked within the accounting read. A concurrent change
between cohort discovery and amounts returns `cohort_changed`. Contributor cursors
bind instance, caller context, creation/search/status filters and a deterministic
fingerprint of the ordered contribution set. A settlement, correction, attempt or
permission change produces `snapshot_changed` with no stale rows. The current total
and coverage are still shown, with an explicit first-page refresh. Pagination never
silently combines records from different observations.

`Loom.measurements/5` accepts the same contributor options. Its totals and exact
retained attempt reports come from one coherent read. Missing metric fields, conflicts
and pending execution remain visible through report and execution state. It does not
sum nested activity counters or recursively add child reports. The Usage tab links
each contributor to the exact attempt's retained report and correction history.

The dashboard uses 25-row pages and preserves workspace, cohort filters and page
position on the detail/return path. Filtering starts at the first contributor page.
Changing data or permissions invalidates old pages rather than retaining stale
amounts. The original graph/timeline and inspector/history layout remains intact.

`usage_history` projects at most 32 corrections for one authorized attempt, alongside
its original and effective verified charge. Zero is a verified value; missing original
or correction metadata stays unknown. Receipt SHA-256 fingerprints identify private
host receipts and are not provider invoices or receipt bodies. Optional
`usage_receipt_links/2` follows the existing 20-entry bounded artifact contract:
local host paths, explicit unavailable/expired/omitted states, and current native
attempt plus document authorization at download time. The dashboard never treats a
link or fingerprint as settlement authority and adds no correction command.

The example host provides an authorized **redacted current accounting record** download,
including identity, budget and durable history; its label distinguishes it from a
provider invoice. It never exports private receipt references, authority or free-form
correction reasons. Production hosts may use the same extension for their authorized
receipt bodies with their own redaction and retention policy.

## Surface and scope decision

Keep Usage under Runs: this query answers current accounting for a creation cohort,
not spend by settlement date, a provider invoice ledger, currency conversion, or a
cross-instance billing workspace. Both cohort and workflow totals now have bounded
supporting-record navigation, satisfying UX-07 without creating a duplicate standalone
Usage surface. These broader billing capabilities need separate product contracts.
Model latency, workflow elapsed duration, reported counters, unresolved reservations
and verified charges remain distinct. No missing estimate or receipt is fabricated.

The [implementation plan](dashboard-implementation-plan.md#ux-07--output-decisions-and-accounting-depth)
contains the completed UX-07 scope; qualification is recorded in
[validation](../validation.md#2026-09-27--ux-07-completion-accounting-contributors-and-settlement-evidence).
