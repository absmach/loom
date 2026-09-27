# UX-07 — Output, decisions and usage investigation

Status: in progress. The first slice improves result and decision reading and
exposes the existing original/effective charge distinction. The graph, timeline,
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

No new total is introduced in this slice. Current contracts have different scopes:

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
  correction. Current public attempt projection does not expose the original and
  correction receipt history. Retained correction events are not a durable receipt
  history substitute.

Implementation sources: `loom_measurements.erl`, `loom_budget.erl`,
`loom_usage_correction.erl`, dashboard `AttemptReport`, and the Runs Usage projection.

## Remaining UX-07 work

1. Provide an authorized, bounded accounting-contributor query aligned with the
   cohort's filters, coverage and current correction semantics. Link each amount
   to the exact run/step/attempt. Keep partial or changing coverage explicit.
2. Project durable settlement/correction receipt references and bounded correction
   history for an attempt; retain original, effective and reservation values as
   separate concepts. Define host-owned receipt access/redaction before links.
3. Validate drill-down/aggregate agreement across missing and pending reports,
   verified zero, corrections, revoked access, pagination and concurrent changes.
   Do not add parent/child reports or nested model activity counters twice.
4. Reassess standalone Usage only after the cross-run query and drill-down contracts
   are ready. Keep model latency, workflow elapsed time, estimates and settled
   accounting distinct; never combine currencies without an explicit contract.

UX-07 is not complete until the accounting drill-down acceptance criteria in the
[implementation plan](dashboard-implementation-plan.md#ux-07--output-decisions-and-accounting-depth)
are met.
