# D6 qualification

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../README.md) and
> [current status and roadmap](../internal/roadmap.md). Original evidence and limits remain below.

**Status: complete, including the explicitly authorized three-item follow-up**,
2026-09-22.
The pre-existing work was committed and pushed to `main` as `4d0f5b4` before this work.
The follow-up implementation and closure documentation are delivered together.

## Fixed acceptance scope

The original D6 definition in roadmap revision `4ae079f` required agent/model/tool
activity, token/usage/cost accounting and reservations, artifact/evaluation views,
human decision history, scoped product extensions and explicit unknown usage.
Its completion gate was:

> A coding workflow and a non-coding product workflow use the same contracts and
> dashboard; neither adds product fields or policies to the engine.

That generic gate was already qualified at `4d0f5b4`. The user subsequently explicitly
requested three additions together: durable model/source attribution, late/corrected
usage, and artifact lifecycle closure. The current delivery implements that bounded
scope through generic host contracts. Provider-specific parsers, Airlock integration,
SaaS deployment and an archive service are not included. These future tracks do not
reopen D6 implicitly.

## Acceptance map

| Original requirement | Delivered behavior and evidence |
| --- | --- |
| Shared coding/non-coding contracts and dashboard | `check_code_inspection.py` runs actual coding and non-coding workflows through public SDK contracts and the same inspection renderer. Independent package consumers and the architecture check enforce dependency boundaries. |
| Generic agent/model/tool activity | Host-redacted activity metadata supplies category, status, provider/model labels and scoped counters. The dashboard reads these fields without a provider registry or parser. Component tests use arbitrary labels, malformed metadata, withheld records and escaping; native/host/browser checks cover scope, reconnect, pause and revocation. Explicit host identities now survive rolling pruning, with a bounded revision audit. |
| Usage across retries, repairs and unsuccessful work | Generic retained absolute attempt counters and coherent workflow sums include every retained attempt, including failed, superseded and uncertain attempts. Native measurement tests cover more than five attempts, conflicts, unknown coverage, bounded scans, overflow and persistence. Host revisions replace effective absolute counters without adding a second report to totals. Unknown totals remain unknown. |
| Cost and budget reservations | Existing qualified native budget accounting retains reservations and host-verified settlement independently of unverified token counts. Recovery, remote execution, budget administration and browser checks remain passing. Token prices are not inferred by the dashboard. |
| Artifacts and evaluations | Generic host callbacks provide facts/checks/text/diffs, evaluation provenance, comparisons and environment records. Artifact catalogs provide scoped links, availability, sizes and checksums. Host/native revocation, malformed identities, omission, restore and byte verification are covered. Hosts own artifact bytes. Supported JSON/patch formats and archival duties are settled; expiry rejects saved links and missing Git objects require host restoration. |
| Human decision history | Approval history, exact decision bookmarks, candidate links and current-gate navigation are implemented and tested, including passive reload/reconnect, keyboard and mobile behavior. |
| Coding-specific evidence outside the engine | Loom Code supplies Git diff/check/candidate/branch evidence through generic panels. Optional patch exports reproduce the recorded tree. Architecture checks pass with 63 engine / 15 product modules; the dashboard and SDK do not depend on Loom Code. |

Canonical contracts: [activity](design/model-activity.md),
[measurements](design/attempt-measurements.md), [host attempt reports](design/attempt-reports.md), [attribution](design/model-attribution.md),
[inspection](design/product-inspection.md), [evaluation comparison](design/evaluation-comparison.md),
[artifact catalogs](design/artifact-availability.md), [approval history](design/approval-history.md)
and [budget accounting](design/runtime-budget.md).

## Candidate and evidence

Base commit: `4d0f5b4`. Combined qualification report:
`/tmp/loom-d6-reports-lifecycle/report.json`: **all 28 stages passed** against
one unchanged non-Markdown source fingerprint:

```text
406b1f24b528d4b174f337ca58214afdeaa2c8cac7fb8aca11dad103f4f29c7d
```

**565 suite tests passed:** native 250, SDK 39, Code 65, dashboard 63, remote host 11,
dashboard host 135, and separate retention profile 2. Two independent package-consumer
tests also passed. Chromium 151.0.7922.34 passed the complete browser run in 100.03
seconds, including retained attribution, corrected usage and report history staying
open through refresh. The mobile report panel was also visually inspected.

The full run includes native/SDK/product/dashboard/host suites, ETS/Mnesia
concurrent revision checks, schema upgrade and pre-upgrade backup, multi-VM
backup/restore and abrupt reopen with exact report history and idempotent replay,
artifact expiry/download authority, external object loss/restoration, package
consumers, release construction and real Chromium keyboard/mobile checks.
All agent execution fixtures are local and deterministic; no paid model calls.

The previous closed baseline had 559 suite tests plus two independent consumer
tests. Its evidence remains in `/tmp/loom-d6-opencode-usage/report.json` and the
explicitly linked final browser rerun `/tmp/loom-d6-opencode-browser/report.json`.
That earlier failed browser timing assertion was not rewritten as a green full run.
Current qualification tests the expanded profile against one source fingerprint.

The owned live preview at `http://localhost:4115/loom` was refreshed with its existing
database. A schema-9 pre-upgrade backup was retained. A read-only browser check
verified the existing 316-byte JSON artifact, its unchanged SHA-256, reconnect/mobile
layout and both recurring schedules still paused. No preview runs were created.

## Supported behavior and explicit limits

- Activity remains bounded and rolling: 64 retained records and 1024 captured per
  attempt. Explicit host attribution survives those bounds; legacy activity identities
  are not silently backfilled or turned into a per-model accounting ledger.
- Host attempt reports allow at most 32 revisions, 8192 encoded bytes per command,
  8 identities and 16 counters. Further new revisions fail closed. Original worker
  reports remain immutable; the authorized host command can supersede their effective
  values while retaining an audit. Authority is checked again on duplicate replay.
- Reports and receipts survive Mnesia restart/full backup at the captured recovery
  point; ETS is ephemeral. Schema 9 fences older binaries with a pre-upgrade backup
  for nonempty data. Deleting whole attempt/activity records loses their evidence;
  no unbounded audit/archive or new retention worker is promised.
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

The release runner retains its historical D3 filename. For a manual check, open the dashboard and click **Start a sample run** once. Select
**draft**, inspect **Retained attribution**, then expand **Report history**. The host
reports two synthetic identities and corrects input tokens from 123 to 125 after
completion. Current attempt/workflow totals show 125; historical activity still
shows its original 123. No recurring schedule needs enabling. See the
[step-by-step guide](design/attempt-reports.md#dashboard-and-how-to-test).

## Delivery status

Implementation and qualification are complete for the agreed scope. No additional
D6 feature is required. Airlock and shared-service deployment remain separate future tracks.
