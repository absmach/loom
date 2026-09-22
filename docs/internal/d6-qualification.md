# D6 qualification

**Status: complete for the generic evidence profile**, 2026-09-22.
Implementation and qualification are complete in the current working tree; the
latest activity/reporting changes and this closure record are not yet committed.

## Fixed acceptance scope

The original D6 definition in roadmap revision `4ae079f` required agent/model/tool
activity, token/usage/cost accounting and reservations, artifact/evaluation views,
human decision history, scoped product extensions and explicit unknown usage.
Its completion gate was:

> A coding workflow and a non-coding product workflow use the same contracts and
> dashboard; neither adds product fields or policies to the engine.

The user clarified that deployers integrate agents and submit normalized data.
The audit found that this gate is already implemented and qualified. Subsequent
plans had incorrectly promoted optional provider coverage, late/corrected numeric
reports, attribution beyond activity retention and additional archival work into
D6 blockers. Those additions are not part of this milestone's acceptance scope.
This closure does not implement or claim those capabilities.

## Acceptance map

| Original requirement | Delivered behavior and evidence |
| --- | --- |
| Shared coding/non-coding contracts and dashboard | `check_code_inspection.py` runs actual coding and non-coding workflows through public SDK contracts and the same inspection renderer. Independent package consumers and the architecture check enforce dependency boundaries. |
| Generic agent/model/tool activity | Host-redacted activity metadata supplies category, status, provider/model labels and scoped counters. The dashboard reads these fields without a provider registry or parser. Component tests use arbitrary labels, malformed metadata, withheld records and escaping; native/host/browser checks cover scope, reconnect, pause and revocation. |
| Usage across retries, repairs and unsuccessful work | Generic retained absolute attempt counters and coherent workflow sums include every retained attempt, including failed, superseded and uncertain attempts. Native measurement tests cover more than five attempts, conflicts, unknown coverage, bounded scans, overflow and persistence. Unknown totals remain unknown. |
| Cost and budget reservations | Existing qualified native budget accounting retains reservations and host-verified settlement independently of unverified token counts. Recovery, remote execution, budget administration and browser checks remain passing. Token prices are not inferred by the dashboard. |
| Artifacts and evaluations | Generic host callbacks provide facts/checks/text/diffs, evaluation provenance, comparisons and environment records. Artifact catalogs provide scoped links, availability, sizes and checksums. Host/native revocation, malformed identities, omission, restore and byte verification are covered. Hosts own artifact bytes. |
| Human decision history | Approval history, exact decision bookmarks, candidate links and current-gate navigation are implemented and tested, including passive reload/reconnect, keyboard and mobile behavior. |
| Coding-specific evidence outside the engine | Loom Code supplies Git diff/check/candidate/branch evidence through generic panels. Optional patch exports reproduce the recorded tree. Architecture checks pass with 62 engine / 15 product modules; the dashboard and SDK do not depend on Loom Code. |

Canonical contracts: [activity](design/model-activity.md),
[measurements](design/attempt-measurements.md), [attribution](design/model-attribution.md),
[inspection](design/product-inspection.md), [evaluation comparison](design/evaluation-comparison.md),
[artifact catalogs](design/artifact-availability.md), [approval history](design/approval-history.md)
and [budget accounting](design/runtime-budget.md).

## Qualified candidate and evidence

Base commit: `a16e894`. Final non-Markdown source fingerprint:

```text
645b8294c77ea94b1b68f321ab9ce30b9229c2755b375122ef2419a14a4f1af0
```

All **559 suite tests** passed: native 247, SDK 39, Code 64, dashboard 63,
remote host 11, dashboard host 133 and separate retention profile 2. Two independent
consumer tests also passed. Architecture, formatting, xref, crash/restart,
backup/restore, remote recovery, packaging and production release passed.

Evidence has two explicitly linked reports:

- `/tmp/loom-d6-opencode-usage/report.json`: 27 non-browser stages passed; the
  original browser run failed a schedule-form timing assertion. Its source hash is
  `801720b89de87238305c1f4cb50a8da0f4549d5bb26473eaf10e34f38d555c5c`.
- `/tmp/loom-d6-opencode-browser/report.json`: final diff check and complete browser
  rerun passed after the assertion waited for LiveView's hidden state. Chromium
  151.0.7922.34 completed in 92.91 seconds. This records the final hash above.

The sole intervening non-Markdown change was that browser wait assertion. The
closure audit verified both reports, all stage outcomes, current source equality
and the original fingerprint reconstructed with that assertion reverted in memory.
The first report remains marked failed; it is not presented as an uninterrupted
green full run. No application change was made after the passing suites.

Closure changes are documentation-only. Previously passed checks were not repeated
without a source change. No paid model calls or preview runs were added. The live
preview was already refreshed with its existing database and both schedules paused.

## Supported behavior and explicit limits

- Activity is bounded and rolling: 64 retained records and 1024 captured per attempt.
  Reported model identities currently share that lifecycle; they are not a durable
  per-model accounting ledger.
- Retained numeric measurements use the current local-executor contract: one
  immutable absolute report per attempt, idempotent repeats and sticky conflicts.
  Post-completion submission and numeric corrections are not implemented.
- Producers own coverage. Per-step observations do not become whole-attempt totals.
  A new agent can send the existing generic contract without dashboard changes;
  native authorization and schema bounds still apply.
- Hosts own evaluation production, artifact storage, expiry and download authority.
  Catalog states do not imply Loom archives bytes. Native backup cannot restore
  an external Git repository or object store; missing artifacts remain unavailable.
- Token counts are unverified observations; host-verified charges use the separate
  budget contract. Existing D3–D5 single-owner, recovery and workload limits remain.
- Provider-specific CLI adapters and coding exports are optional product integrations,
  not a dashboard-supported-provider matrix. Airlock and shared-service/SaaS work
  remain separate future tracks.

These limits are part of the closed profile, not an accumulating list of D6 tasks.
Future extensions require a separately agreed scope and must not reopen this
milestone implicitly.

## How to check

For the shared coding/non-coding contract check, choose a new output directory:

```sh
python3 scripts/check_code_inspection.py --artifacts-dir /tmp/loom-d6-check
```

This uses local deterministic fixtures and saves activity HTML, patches and
checksum manifests. For the complete supported-profile suite:

```sh
CHROMIUM_PATH=/path/to/chrome \
python3 scripts/check_d3_release.py --output /tmp/loom-d6-full-check
```

The release runner retains its historical D3 filename. In the existing preview,
inspect a completed attempt's artifact details, evaluation panels and approval
history; old missing data remains Unknown. The saved activity report at
`/tmp/loom-d6-opencode-usage/code-inspection-artifacts/opencode/model-activity.html`
demonstrates step-scoped evidence without creating a preview run.

## Remaining delivery action

Commit and push the reviewed working-tree changes when requested. No additional
D6 feature implementation is required by the original acceptance gate.
