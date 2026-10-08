# Needs attention: unresolved issue contract

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

UX-06 complete. `Loom.attention/3` / `loom_query:attention/3` serves the independent
`/attention` dashboard route. Run creation filters do not apply. Existing
`?status=waiting_for_approval` URLs remain ordinary run-list filters.

## Discovery and authority

Discover raw `active`, `cancelling`, and `suspended` workflows through the existing
instance/scope/status/finish index, including unknown finish times and all creation
ages. Terminal history does not consume this discovery bound. Current candidates
are bounded before materialization (default/max 10,000), then checked against host
`list` and per-workflow `read` authority. Authorized full workflow records and
attempts are classified in one coherent read transaction. The attempt cohort is
also bounded (default/max 10,000). Host callbacks run outside retryable transactions;
list/read authority is rechecked after the snapshot. Rows and counts use only the
readable cohort. Exceeding either bound returns an error, never partial counts.

The UI cannot infer issues, authorize actions, or dispatch commands from this query.
It links to existing exact gate/attempt inspection. Those pages re-read evidence,
revision and authority before presenting or accepting actions.

## Identity, age and resolution

| Kind | Current durable evidence | Target / recorded age | Resolution |
| --- | --- | --- | --- |
| Approval needed | Active workflow, step `waiting_gate` | Step and approval occurrence; recorded wait entry | Gate exits waiting, or workflow ceases to be active |
| Outcome unknown | Uncertain attempt, no pending cleanup and no current checked safely-retryable certificate | Exact step/attempt; execution finish boundary when recorded | Authoritative terminal outcome, supersession, or replacement by cleanup/recovery classification |
| Cleanup unconfirmed | Uncertain attempt with cancellation request | Exact step/attempt; cancellation request time | Authoritative terminal outcome or supersession |
| Recovery required (attempt) | Uncertain attempt with checked `safely_retryable` result and no cleanup request | Exact step/attempt; check completion time | Retry/supersession, changed recovery evidence, or terminal outcome |
| Recovery required (run) | Suspended workflow without unresolved attempt issues or admission holds | Workflow; recorded suspension entry | Workflow leaves suspended state |
| Capacity hold | Explicit admission suspension after outstanding-operation denial | Exact step/denied attempt; atomic admission time | Authorized resume or guarded cancellation |
| Budget hold | Explicit admission suspension after budget denial | Exact step/denied attempt; atomic admission time | Authorized resume or guarded cancellation |

Issue IDs hash workflow, kind, step, attempt and approval occurrence. They identify
an unresolved slot, not an event or immutable incident ledger. Repeated events,
queries and command replays cannot duplicate the slot. There is at most one accepted
cancellation command per attempt; replay preserves its request timestamp. A run-level
recovery slot can recur on a later suspension. Its recorded suspension time is written atomically on entry,
preserved through reconciliation and removed when leaving suspension. Existing
suspended records without this field retain unknown age rather than using their
last update or historical finish as an invented boundary.

Cleanup takes precedence over unknown outcome for the same attempt. Attempt-level
issues and admission holds suppress the generic run recovery issue. Suspended gates are represented by
recovery rather than an approval invitation that cannot yet be acted on. Resolving
an external outcome does not itself resume the workflow: the run recovery issue
remains until an explicit authorized continuation or other lifecycle transition.

Missing issue timing is displayed as **Not recorded**. Run age is shown separately.
No reconstruction from a rolling event log, dependency timing or wall-clock guess.

## Pages and freshness

Issue-type counts describe the complete readable bounded cohort before the selected
kind filter. Pages contain at most 100 issues (default 20). Order is recorded issue
start ascending, then stable issue ID; unknown starts sort last. Opaque keyset
cursors bind to instance, exact context (scope and actor), and kind. Invalid or
cross-context cursors fail visibly. Resolved earlier rows do not shift later pages.
Each page/poll is a fresh observation, not a frozen incident snapshot; newly added
issues before the cursor are discovered with Refresh inbox / First page. Dashboard
polling rechecks access and removes resolved or revoked rows and counts. Errors
remove stale data and never display a false zero.

## Admission holds and resolution

Definitions may explicitly choose `admission_policy: :suspend`; omitted or `:fail`
retains the existing terminal-denial behavior. This immutable policy applies to
outstanding-operation and budget admission, not ordinary local worker queueing.
Legacy failed runs are not reclassified as unresolved incidents.

At denial, the denied attempt and hold (kind, reason, step, attempt, admission time)
commit atomically, before any intent or adapter dispatch. The scheduler closes
further admission, quiesces parallel work under existing effect rules, and suspends
the workflow. An unresolved parallel effect remains a separate unknown-outcome or
cleanup issue; the hold never certifies external work as stopped.

Holds persist across restart. Their original reason, issue ID and age remain stable
when limits change. `current_reason` is a fresh admission probe, not a reservation:
`ready` means the current limits permit admission, while the issue remains open
until explicit continuation. The UI says **Capacity hold / Budget hold**, shows
when limits now allow admission, and links to the exact denied attempt and existing
Execution/Usage controls. It does not expose other workflows' identities or counts.

`resume` uses the existing revision, command ID, current host authority, compatible
operation registration, deadline, attempt bounds, and verified-outcome checks. It
also rechecks current admission conditions. A failed check consumes no attempt.
An accepted continuation clears the old hold atomically and schedules a fresh
attempt with another atomic admission check. A concurrent limit change or competing
reservation may create a new hold; it cannot bypass admission or dispatch the old
denied attempt. Raising a limit, polling, reconnecting and restarting never resume
work automatically. Existing charges and the immutable workflow budget survive.
While budget admission is enabled, an exhausted workflow budget requires cancellation and a separately reviewed new
workflow rather than silently increasing the original allowance.

`cancel` can close a suspended admission hold only when every attempt is settled
(no queued, running or uncertain attempt). It rechecks revision and eligibility in
the commit transaction, records the existing command receipt/audit, cancels pending
steps and clears holds without invoking an adapter. Repeated commands return the
same receipt. Unknown effects must be reconciled first; their evidence is never
cleared by held-run cancellation. Action availability remains host-controlled.

Cleanup classification concerns the recorded external cancellation outcome only;
there is no independent resource-cleanup evidence to infer from it. This is the
explicit boundary of the six-category inbox, not an inferred cleanup guarantee.
