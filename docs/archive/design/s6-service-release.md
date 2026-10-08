# S6: operational lifecycle and single-owner release

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

Status: implemented and qualified within the bounded single-owner profile below.
Based on S5 `8a5723f`; no Atomic or companion Airlock source changes.

## Contracts

Active-checkpoint recovery is explicit settlement, not automatic execution replay.
A trusted independent verifier supplies a digest-bound disposition for every attempt,
known call usage and stopped-session evidence. Loom atomically settles those records
and closes the interrupted workflow as cancelled while preserving verified effects.
Unknown outcomes block settlement. Every affected parent/child must be settled before
reopening the independent epoch. Existing verified charges cannot be rewritten.

Retirement permanently closes an exact application/tenant/resource namespace in the
independent recovery authority before local expiry. New submissions under that scope
are rejected even after restoring a pre-retirement engine snapshot. Only verified,
pruned workflows can expire, in bounded resumable pages. Canonical usage and archive
manifests remain available; charges move transactionally from attempts to historical
accounting before native identities disappear. Financial evidence is not garbage.
Archive cleanup only removes unreferenced objects in an exclusively owned file store,
under the same process lock as archive publication/prune, with reviewed preview and
bounded pages. Existing unowned archive directories cannot silently enable GC.

Admission drain is durable and rejects new root submissions while allowing existing
work and children to finish. Readiness includes storage/owner liveness, schema,
recovery epoch and drain state. Credentials are resolved on every request through a
validated, atomically replaceable host credential file; staged old/new credentials
permit rotation without embedding tokens in release configuration. Deployment remains
single-owner; no automatic failover or destructive schema downgrade is introduced.

The remote operator page uses only public client methods through a trusted resolver.
It refreshes authority before observations and mutations, preserves reviewed revisions
and stable command IDs, and clears stale views when access is revoked. Browser input
never selects credentials, native modules or scope.

## Acceptance profile declared before measurement

Qualification owns disposable PostgreSQL databases and loopback listeners. It uses
two application scopes, deterministic remote operations, eight concurrent submitters,
256 completed runs plus at least 1,024 historical calls, and a sustained 60-second
traffic phase. Request p95 must remain below 2,000 ms and achieved throughput at
least two completed one-step runs/second in that phase. No duplicate effects/charges,
cross-scope reads, quota overshoot or stale-writer acceptance is allowed. Drain must
reject new roots and allow accepted work to settle. Credential revocation must apply
to the next request. Idle retained BEAM memory growth after the phase must stay below
128 MiB. These are qualification thresholds for this declared local fixture, not
production capacity claims; hardware, observed values and failures will be retained.

The combined failure scenario rotates credentials, interrupts work, restores an older
active snapshot against newer independent effects, settles verified calls, retires
and expires a scope, replays old commands, and runs archive GC without losing live
objects. Existing HTTP/Airlock, cold-process, native PostgreSQL and SDK regression
checks must also pass on the same source candidate. Packaging and upgrade/compatibility
checks ship with operational runbooks. Atomic cutover is S7; W19 author tooling is later.

## Review decisions and compatibility

- Interrupted execution is closed as cancelled after independently verified settlement;
  automatic downstream replay is deliberately outside the recovery contract.
- Retirement is irreversible and precedes identity expiry in the independent authority.
  Financial history, manifests, schedule deduplication and scope tombstones remain.
  The retained expired workflow ID is private evidence, excluded from public schedule
  projections so it cannot bypass workflow read authority.
- GC saves its exact plan before deletion, tolerates already-deleted candidates,
  protects newly referenced content on retry and rechecks directory ownership before
  every deletion attempt. Corrupt manifests, changed files or uncertain ownership fail closed.
- The supplied adapter implements scoped admission and retirement. Startup rejects
  custom adapters lacking the new callbacks; no legacy fallback bypasses retirement.
- Runtime source is schema 14; explicit upgrade tests exercise 9→13→14. Deployment
  remains single-owner with deliberate shutdown/start and no destructive downgrade.
- The operator dashboard resolves remote credentials only on the host and rechecks
  workspace identity on confirmation. Existing detailed workflow pages keep their
  normal host integration. Native and remote control contracts remain equivalent.

## Evidence collection

The final qualification reports are retained under `../qualification/s6/`.
Earlier diagnostic runs caught fixture syntax/setup issues before measuring load;
the first measured diagnostic completed 267 runs in 61.2 seconds at 4.36 runs/s,
270 ms request p95 and approximately 11 MiB retained-memory growth. Those values
are diagnostic, not the final release measurements. A later review added GC owner
revalidation and private schedule-expiry evidence; superseded running qualification
jobs were stopped and their disposable databases cleaned up. The final gates run
against the corrected source digest. Thresholds above have not been relaxed.

The full programme remains open: S7 Atomic shadow/cutover and provider/issuer/ingress
qualification, S8 additional real products, S9 HA/expanded scale and W19 dedicated
agent-authoring tools keep their separate acceptance gates. No Atomic or companion
Airlock source is changed by this slice.

### Final workload measurement

The source-bound lifecycle report passed with **263 completed runs in 60.992 s**,
**3,695 HTTP requests**, **273.856 ms p95**, **4.312 runs/s** and **12,425,296 bytes**
(11.85 MiB) retained BEAM memory growth. Two applications, eight concurrent submitters
and 1,024 historical calls were exercised. Duplicate effects, duplicate charges and
cross-scope reads were zero; exact scoped usage totals and no held attempts were
asserted after completion. The warm-up run is excluded from the measured run count.
All predeclared thresholds passed without adjustment.

This ran on x86-64 Linux, Intel Core Ultra 9 185H, approximately 31 GiB host RAM,
OTP 29 with 22 online schedulers in the load VM. Other independent regression
qualifications ran on the same host; package builds completed before the traffic
phase. These are observed deterministic local-fixture results, not production sizing.
The [lifecycle report](../../internal/qualification/s6/lifecycle-report.json) includes the active
rollback result, timings, thresholds and cleanup. The [local checks](../../internal/qualification/s6/local-checks.json)
record the hardware, dashboard/client tests, architecture boundary and API count;
the [package report](../../internal/qualification/s6/dashboard-package-report.json) records an
isolated Git-pinned consumer release with packaged assets and PostgreSQL storage.

### Service and package gates

The [HTTP report](../../internal/qualification/s6/http-report.json) passed 92 server tests;
the five S6 PostgreSQL cases are intentionally excluded from that general runner
and passed in the dedicated 16-test lifecycle/contract gate. Nine cross-application
Airlock tests passed with the unchanged companion candidate. The same pipeline
qualified schema 9→13→14, cold named-pool recovery and the packaged service.

The [cold-process report](../../internal/qualification/s6/cold-process-report.json) covers seven
server VMs and ten independent worker/fleet VMs, worker journal replay, loss of
completion replies, same-attempt recovery, cancellation, loops, signals, approvals
and tracing. The runner also asserts credential-file rotation with immediate
revocation, health probes and drain readiness before its existing legacy checks
list is initialized; those additional assertions are recorded explicitly in the
retained report. It passed on the same final source digest.

### Native regression gate and final candidate

The [PostgreSQL report](../../internal/qualification/s6/postgres-report.json) passed migrations,
TLS/runtime permissions, owner/commit-loss handling, cold-VM recovery, payload and
collection tests, **200 native tests across 190 PostgreSQL fixture instances**, and
**81 SDK tests** (2 skipped by the suite). The native suite includes the expired schedule identity privacy
regression. Dashboard tests: 115; independent client tests: 4. Architecture and
OpenAPI generation checks pass; the catalogue contains 102 HTTP operations.

All six retained reports identify final source digest
`0840a0a1565fa32ac22823ed79a26ab487e14ada9d07cb39dc03236ff7a6e18c`.
Disposable qualification databases were cleaned up. Qualification ran on the implementation before commit; S5 is the base commit,
not the tested S6 source identifier. The digest binds the reports to the S6 source.
This closes the combined S5 operational completion/S6 bounded service release.
The next implementation stage is S7 offline/shadow Atomic integration, followed by
its explicit production cutover gate. W19 remains sequenced separately.
