# Loom v0.1.0 platform qualification — 8 October 2026

This release closes the Loom platform scope selected by the owner. Jarvis will be
an application in a separate repository. Atomic production migration, live model
provider acceptance and independent model-driven authoring trials remain deferred;
none is represented as passing by this release.

The release candidate starts from `2d6f16d6c68f7aba60929fa4280e8a6fe9b21399`.
Reports identify the actual source digest, including uncommitted implementation
and qualification changes. Git revision fields refer to that parent, not to an
unchanged parent tree. Documentation is excluded from the runner's source digest.
The release commit and annotated tag bind the reviewed documentation and reports.

## Evidence

| Boundary | Result |
| --- | --- |
| Architecture, clean native build/Xref and six format scopes | Passed |
| Native contract smoke tests | 28 passed |
| Dashboard components / PostgreSQL host tests | 115 / 197 passed; 2 host exclusions |
| Dashboard browser / timeline browser | 49 / 11 checks passed |
| Dashboard fresh Git consumer and packaged release | Passed |
| PostgreSQL native workflows | 200 passed across 190 PostgreSQL instances |
| SDK with PostgreSQL | 89 passed; 2 skipped |
| Effects / durable outbox | 9 / 21 native tests passed; SDK boundaries passed |
| Remote host / Loom Code | 14 / 78 tests passed; release checks passed |
| Embedded path and Git consumers | Passed, including four release boots and crash recovery |
| Client / server / Airlock adapter contracts | 6 / 91 / 13 passed; 19 server exclusions |
| Service release / local Docker host and worker images | Built successfully |
| Deterministic authoring through Compose | E1–E6 passed; 59 steps passed; cleanup passed |

The server's standalone contract run excludes database-gated cases; its exclusion
count is retained rather than counted as passing. The PostgreSQL host/integration
runs have their own recorded scope. The [authoring report](authoring-report.json)
records twelve retained worker receipts, no receipt reexecution after restart,
approval-blocked publication, reviewed version promotion and all six deterministic
cases. Its fingerprint covers the authoring runner's broader source/Compose inputs
with a different hashing algorithm; it is not the functional runner's digest.
Its image IDs match the retained Docker build report.

[Dashboard](dashboard-report.json), [engine](engine-report.json),
[effects](effects-report.json), [outbox](outbox-report.json),
[remote host](remote-report.json), [Loom Code](code-report.json),
[embedded package](embedded-report.json) and
[supplemental checks](supplemental-report.json) retain the actual steps.
[Browser](dashboard-browser.json) and [timeline](dashboard-timeline-browser.json)
reports enumerate their checks. [Docker builds](docker-builds.json) identify the
local images, and [source comparisons](validation-delta.json) bind the earlier
passing boundaries to the final source. The [evidence index](evidence-index.json)
retains original report hashes, failed-attempt summaries and raw log digests.
The failed parent reports are retained as
[preflight and initial integration](preflight-and-first-retry.json) and
[remaining integration](integration-attempt.json); passing children are identified
individually, not inferred from either failed aggregate.

## Corrections found during qualification

- The dashboard accounting disclosure closed during automatic refresh. Its
  `open` attribute now survives LiveView patches. The browser regression opens
  the disclosure, waits for an actual freshness update and asserts it stays open.
- Fresh package snapshots omitted new dependencies. Native and embedded snapshots
  now include `loom_trace`; the dashboard consumer also fetches its server and
  sample worker from the same Git checkout. Package checks build and boot releases
  after removing the source snapshot and development assets.
- Existing formatting drift failed the release format check. Formatting was
  applied without changing those modules' behavior.
- The migration test used deliberately short runtime timeout settings for four
  concurrent full-schema installations. It now uses the existing administrative
  defaults for installation and retains a separate short-lock-timeout assertion
  that also checks no partial schema is committed. Product timeouts are unchanged.
- An asynchronous authoring test counted every atom in the VM, including atoms
  created by unrelated module loading. It now proves each unique unknown input
  key is absent from the atom table before and after decoding, while preserving
  the bounded-payload and bounded-diagnostic assertions.
- The embedded release probe still expected migrations 1–9. It now requires
  exactly versions 1–15 and verifies every packaged SQL checksum before its
  four-boot persistence and abrupt-halt recovery exercise.
- Recovery can expose a suspended snapshot before final bookkeeping advances its
  revision. The embedded probe assumed its first resume would always be accepted.
  On an explicit stale-revision rejection it now rereads once, requires a higher
  revision with identical steps and eligible suspended state, and creates a new
  reviewed command. The accepted command must still replay its identical receipt.
  This preserves the public optimistic-concurrency contract and changes no runtime
  behavior or timeout.

Failed attempts are retained alongside the passing evidence. The first aggregate
release command did not pass end to end; the final record combines the passing
boundaries after these corrections. It does not rewrite failed attempts as passes.

The dashboard and Docker builds passed before three qualification-only corrections;
the engine, effects, outbox, remote and code gates passed before the last embedded
probe correction. Reconstructing those source digests with only the identified
assertion files restored proves all other source is unchanged. The corrected
foundation/authoring tests passed in the engine and subsequent integrations; the
embedded probe is checked in the final package run. This preserves earlier passing
evidence without claiming those boundaries were rerun after unrelated test edits.

## Scope and environment

The qualification environment uses Elixir 1.20.2, OTP 29 and PostgreSQL 18.6.
Minimum supported versions are declared but have not been separately qualified.
Database tests use runner-owned disposable containers; workers and providers use
local deterministic fixtures. Local Docker images are built but not published.
No production deployment, paid provider call, live cohort activation or legacy
retirement is part of this release.

Earlier feature-specific evidence retains its original limits: coordinator HA
uses two processes on one machine and one PostgreSQL primary, with nine scenarios
and a ten-minute load run. It does not establish separate-host redundancy,
database promotion, long soaks or unrestricted production capacity. See the
[release notes](../../../releases/v0.1.0.md) and the linked feature records.

Raw evidence directory: `/tmp/loom-v0.1.0-iyn9geqq`. Disposable configurations,
credentials, certificates and raw logs remain local. Reviewed JSON reports and
log hashes are retained here; log paths in reports refer to that original run.
