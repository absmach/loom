# Recorded evaluation environment

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

**Delivered slice:** execution-time environment inventory for D6 evaluations.
**Date:** 2026-09-22

The shared evaluation provenance contract now accepts an optional bounded
`environment` inventory. It records runtime, tool, dependency or image versions
alongside the existing evaluator identity and candidate fingerprint. The dashboard
shows it inside Evaluation details and comparison's Evaluation identities. There
are no new engine fields, operation versions or native storage migrations.

## Contract and interpretation

The optional provenance key is `environment: nil` or a list of string-keyed maps:

```elixir
environment: [
  %{"kind" => "runtime", "name" => "Elixir", "version" => "1.19.5", "source" => "observed"},
  %{"kind" => "dependency", "name" => "Business rules", "version" => "release-7", "source" => "declared"}
]
```

Each entry has exactly `kind`, `name`, `version` and `source`. Kinds are `runtime`,
`tool`, `dependency` and `image`; sources are `observed` and `declared`. Names are
nonblank UTF-8 strings up to 64 bytes and versions up to 160 bytes. There are at
most eight entries, unique by kind/name, and at most 2048 JSON-encoded bytes in the
inventory. The full inspection report still has its original 32 KiB bound.
Malformed inventories fail report validation; missing, nil or empty inventory
remains Unknown. Display never fills historical gaps using current configuration.
Existing outputs remain readable by the new dashboard. Earlier dashboard versions
with strict provenance-key validation may reject an extended report as unavailable;
deploy the updated projector and dashboard together. This does not change stored
workflow schemas or the execution protocol.

Observed means the host captured the value during execution. Declared means the
host supplied a configured value. Both remain host assertions, not independently
verified attestations. An inventory is always partial: unlisted components are
unknown. An image label, package version or matching inventory does not prove
identical binaries, complete dependencies or a reproducible environment.

## Producers and lifecycle

Loom Code captures Erlang/OTP, Elixir and the loaded Loom Code package version
immediately before validation. It also observes `git --version` through the existing
bounded process runner, with a one-second/256-byte limit capped by the operation's
remaining timeout. Unavailable, interrupted, malformed or oversized Git version
observations are omitted. Version capture is optional diagnostic evidence; failure
to observe Git does not invent a version or independently fail validation. The
normal operation deadline still applies, including time spent on this observation.

Git is used by the product's repository operations. Its version does not identify
every arbitrary configured check executable or its transitive dependencies.
Capture describes a point in time; checks can subsequently modify their working
environment. The candidate fingerprint remains the tree captured after validation.
No environment variables, executable paths, prompts or source contents are collected
by this inventory. The [dependency/image extension](evaluation-dependencies.md) can
record selected candidate lockfile identities after checks and a host-declared image
digest. It does not discover installed packages or attest running containers.

The non-coding host records Erlang/OTP, Elixir and the loaded Loom Elixir SDK version
with its draft and review evaluations. Carried draft evidence retains the original
inventory; a new reviewer records its own. Both products persist these inventories
with their ordinary evaluation output and preserve them through candidate handoff,
receipt binding, backup/restore and the existing output retention/omission rules.
Inspection reads recorded values only. Legacy records are not rewritten.

## Comparison behavior

Comparison reports one of:

- Recorded environment matches · partial inventory.
- Recorded environment differs.
- Environment unknown on one or both sides.

Entry order is irrelevant. Missing/nil/empty inventories are equivalent unknowns.
Different recorded inventories, including a changed observation source or coverage,
prevent Improved/Regressed labels; original pass/fail outcomes remain visible.
Contradictory inventories claiming the same source evaluation remain conflicting
evaluation identities. Matching partial inventories do not establish complete
environment equivalence.

For compatibility, an unknown inventory does not by itself disable the existing
outcome comparison when evaluator/version and candidate type are known and match.
The unknown environment message is displayed alongside the comparison. Such an
outcome change is not proof that the candidate caused an improvement. Unknown
evaluator provenance still prevents a trend claim, as before.

## How to test

1. In the dashboard, manually **Start a sample run**, select `draft`, then expand
   **Product evidence → Draft evaluation → Evaluation details**. Evaluation
   environment lists the recorded runtime and SDK versions as Observed.
2. Select `review`, open **Compare evaluations**, and choose **draft · Attempt 1**.
   The carried draft checks show the same recorded evaluation and matching partial
   inventory. Expand Evaluation identities to inspect both inventories.
3. Reload/reconnect and wait for live updates. Recorded versions remain unchanged.
   Older runs retain unknown environment information. Keep recurring schedules paused.

Schema/rendering tests cover bounds, unique identities, malformed data, escaping,
source labels and legacy unknowns. Comparison tests cover changed versions, partial
coverage, reordered entries and unknown inventory. Code fixtures check observation
failure, historical values, repair/candidate handoff and shared dashboard rendering
for both CLI fixtures. Non-coding tests cover current permissions and passive reads;
the restore harness verifies exact inventories across backup/restore and abrupt
reopen. Browser checks exercise populated disclosures and comparison on mobile.
No live LLM provider or paid API is needed.

Selected lockfile/image evidence and initial retained model attribution are delivered
in subsequent slices. Deployers own provider integrations and environment capture.
The [D6 closure record](../d6-qualification.md) separates implemented contracts
from optional future extensions.
