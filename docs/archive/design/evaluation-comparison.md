# Recorded evaluation comparison

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

This D6 slice compares two exact attempts within one currently authorized workflow.
The **Compare evaluations** disclosure sits below Product evidence. Its selector
includes attempts from other operation steps, so a Code repair can compare
`validate-1` with `validate-2`, as well as retries within one step. Selecting a
baseline pins both attempt IDs in the URL. Reloading that bookmark reopens the
comparison. Polling preserves the user's disclosure state.
Unchanged form recovery on reconnect leaves the URL alone; deliberate baseline
changes preserve unrelated approval/event selections in the bookmark.

## Scope and identity

The workflow snapshot supplies the picker: currently the latest five attempts per
step. Older retained attempts remain addressable with `compare_step` and
`compare_attempt` in an exact-attempt bookmark; they appear as Bookmarked attempt.
This is not a full attempt-history browser. Baselines are read only when requested;
there is no scan of every attempt's product evidence. Cross-workflow/workspace
comparison is not supported. Changing the selected step/attempt through normal
navigation clears the baseline; switching workspaces clears the run.

The selected report and baseline use the existing bounded `attempt_inspection/2`
contract. Native authorization is checked before baseline extraction and again
afterward. The selected attempt's native access is also checked after the baseline
callback. Hosts still own product permissions and redaction. Missing/expired,
denied, mismatched or invalid baseline reports replace comparison content with an
unavailable message. Selected-report failure hides comparison. Neither side falls
back to another attempt. Source attempt IDs inside provenance remain host assertions,
not navigation targets. Reading does not rerun checks, approve gates or alter runs.

## Comparison rules

Only check panels participate. Panels match by host panel ID; rows match by exact,
case-sensitive label when unique within each side's panel. Hosts must retain those
identities within an evaluator version. Renaming a check appears as absent/added;
duplicate labels are ambiguous and receive no inferred outcome. No fuzzy matching,
text interpretation or aggregate quality score is applied. Each input remains
limited to six panels, twenty rows per panel and 32 KiB by the inspection contract.

Both evaluator name and version must match, and subject labels must identify the
same kind of candidate. Distinct candidate fingerprints are expected during repairs
and are explicitly shown. Matching fingerprints with new evaluation records show
Same candidate. Exact carried provenance and rows show Same recorded evaluation.
Contradictory copies of a source evaluation are marked conflicting. Missing legacy
provenance remains Unknown; changed evaluator/version or candidate type prevents
an improvement/regression claim. Matching versions do not establish equal tools,
dependencies or environments.

[Recorded environment inventories](evaluation-environment.md) add a separate
matching/different/unknown comparison. Known inventory differences prevent trend
claims; matching inventories remain partial. Unknown inventory is explicitly shown
and preserves the existing evaluator-based outcome comparison. Inventory order is
irrelevant, and missing/nil/empty inventories are equivalent unknowns.

Direction is always **baseline → selected**, irrespective of execution order:
failed → passed is Improved, passed → failed is Regressed, identical known outcomes
are Unchanged. Unknown outcomes stay Unknown. Changed details with the same known
outcome are identified separately. Missing rows/panels are absent/added, never
converted into pass/fail. Both original details remain visible and escaped.
Collapsed Evaluation identities show each evaluator/version, subject fingerprint,
source attempt and UTC timestamp without crowding the outcome comparison.

## How to test

1. Open a run at `http://localhost:4115/loom` and select `review`.
2. Below Product evidence, open **Compare evaluations**, then choose **draft ·
   Attempt 1**. Newly created local sample runs show Same recorded evaluation for
   the inherited draft checks, plus the added review panel. Older runs display
   Unknown provenance; they are never backfilled.
3. Reload the URL, wait for live updates, and check that the exact baseline remains
   selected. Open Evaluation identities to inspect both recorded sources.
4. Select Choose an attempt to clear comparison. Selecting a different step also
   clears it. A nonexistent bookmarked baseline displays unavailable evidence.

The disposable Code consumer executes a two-round local repair with failed then
successful Git whitespace checks for both Codex and Claude executable fixtures.
The shared renderer must show Improved from the first validation to the candidate,
and Same recorded evaluation from the second validation to that candidate. No live
LLM provider is called. Non-coding LiveView tests cover passive reads, exact bookmarks,
unknown outcomes, missing/cross-workflow baselines, product revocation and native
revocation during extraction. Browser checks cover keyboard disclosure, selector
persistence, reload, clearing and narrow-screen layout on a disposable host.

The deployer supplies evaluation evidence; comparison requires no provider-specific
integration. See the [current D6 scope](dashboard-roadmap.md#d6--agent-operations-and-product-extensions)
for the closed profile and separately scoped future extensions.
