# D4 qualification

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../README.md) and
> [current status and roadmap](../internal/roadmap.md). Original evidence and limits remain below.

Status: **D4 complete for the measured supported profile**, 2026-09-19. The full
concurrent load matrix and all 26 combined release stages passed on one candidate.

## Final candidate evidence

Base revision: `ce893162f2c166b0e91fa4f1cc096f08ad23e832`. Both runners verified the
same non-Markdown source fingerprint before and after qualification:

```text
317652c279499b190d4de0481276711f91280c48891f7c956eebbb2be0ecbc56
```

Load evidence: `/tmp/loom-d4-load-qualified/report.json`. Combined release evidence:
`/tmp/loom-d4-release-qualified/report.json`. Native **186**, SDK **27**, Loom Code
**30**, dashboard **29**, remote host **11**, dashboard host **52**, retention
profile **1**: **336 suite tests**, plus two independent package-consumer tests.
Recovery/restore/retry/schedule/repair/remote fixtures, package checks, release build
and desktop/mobile Chromium passed. Fresh xref reported 133 unused exports and no
undefined calls; architecture remains 55 engine and 12 product modules.

The measured matrix is 100 primary retained runs with one viewer and 1,000 with
zero/eight viewers, plus 10% separate-resource history in each case. Every profile
has four SDK readers and 80 new local workflows offered at four per second through
four workers. At 1,000/eight, list p95 was **201 ms**, search p95 **542 ms**, completion
p95 **1.48 s** including the 750 ms fixture wait, and maximum offered lag **3 ms**.
All correctness, memory, mailbox and viewer-cleanup gates passed. Hardware, raw
measurements and limitations are in the linked load record.

## Scope and acceptance

D4's observability scope builds on the supported D3 fixed-DAG, single local Mnesia
profile. The milestone does not qualify distributed ownership, arbitrary fleet
sizes or production service-level objectives.

| Acceptance area | Implementation and evidence |
| --- | --- |
| Authorized totals across pagination | Creation-cohort status totals, duration coverage, UTC bounds and stable newest-first cursors; bounded creation index |
| Capacity and execution | Authorized step states, local worker observations and durable reservation totals with separate shared-limit authority |
| Historical outcomes | Finish-time buckets, normalized rates, failed share and known-duration percentiles; schema-4 upgrade/restore |
| Executor visibility | Host-reported inventory, current authority and explicit missing/stale health; authenticated receiver health fixtures |
| Accounting | Verified effective usage, corrections, unresolved reservations and explicit unknown coverage over retained attempts |
| API observations | Opt-in fixed telemetry cells and authorized Prometheus export; ephemeral reset semantics |
| Host navigation | Bounded authorized workspace catalogs, instance switching, bookmarks and revocation handling |
| Concurrent workload | Real Chromium viewers, public SDK readers and local executor submissions; fixed latency, correctness, memory and cleanup gates |
| Integration | Same-source native/SDK/product/dashboard/host, recovery/restore, packaging, release and desktop/mobile browser checks |

The [load design and reproduction guide](design/dashboard-load-qualification.md)
defines the workload and measurement limits. The [validation history](validation.md)
records candidate fingerprints, results and evidence locations. Previous isolated
5,000-record aggregate benchmarks do not imply 5,000 active workflows are qualified.

History and terminal workflow processes remain retained. Idle native processes
hibernate to release transient heaps, while preserving identity and wake-up.
Mnesia snapshot reads remain coherent; shared locks reduce contention without
weakening durable command acknowledgements. Storage remains schema 4. Bulk reads
share physical tables across instances, so instance scopes are authorization/data
boundaries rather than performance isolation boundaries.

D3's [lifecycle and recovery limits](d3-qualification.md) remain in force: event
windows do not expire command receipts or original accounting evidence; full
restore is quiescent; full workflow/payload archival, receipt expiry, historical
accounting backfill and live distributed rollback remain separate work.

After D4 closes, D5 begins with bounded bulk operations: a frozen authorized target
set, explicit preview, per-item outcomes and durable command replay. Recurring
scheduling requires its own ownership, timezone/misfire and occurrence-ID contracts.
