# S5: storage lifecycle and accounting history

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

Status: implemented and qualified within the bounded profile below; all recorded
qualification gates passed. Based on Loom `4df74f7`; companion Airlock `3dce2ee` is unchanged.
No Atomic code or production traffic is changed.

## Delivered scope

- W12: immutable verified archives, exact-scope archived reads, terminal hot-row
  compaction, preserved workflow/call/charge/session identities, bounded retention
  sweeps and account quotas. Accepted identity expiry remains deferred.
- W13: opt-in independent PostgreSQL recovery authority, epoch admission barriers,
  accepted-submission witnesses, verified missing-call imports and counter/resource
  fence floors, mandatory process restart before reopen, and an actual engine
  database rollback/restore against newer independent effects.
- W14: resumable bounded imports, reviewed preview digest, atomic canonical-call
  activation/deduplication, immutable source/unit provenance, append-only corrections,
  and instance budget integration. Imports never create executable workflows.
- Related W9/W10: quotas aggregate application+tenant across resource names;
  `/storage` shows scoped usage, archive/import summaries and recovery state.
- Schema 13, native `Loom.Lifecycle`, independent `Loom.Client.Lifecycle`, 18 strict
  HTTP/OpenAPI operations, capability discovery and `Loom.Client.Retention.sweep/2`.
  The complete service catalogue contains **91 HTTP operations**.

The [public lifecycle guide](../../storage-lifecycle.md) gives exact fields, roles,
configuration, limits and the restore procedure. It is the integration entry point
for Atomic and future services; hosts supply immutable archive storage and verified
external evidence, while Loom owns the reusable orchestration/accounting mechanism.

## Design invariants

Export and hash/readback verification precede prune. The prune transaction compares
all exported rows and current workflow revision, rechecks current authority and
eligibility, and compacts atomically. Missing objects, pending notifications, uncertain
charges, unsettled calls and retained sessions block pruning. Archived workflows
cannot execute again; identical accepted submission replay retains the original ID.
Terminal coordinators are stopped, archived saves refused, and notification creation
checks the archive marker inside its write transaction.

Archive publication is content addressed and idempotent. The file adapter syncs a
temporary file, atomically links it into place and never overwrites existing bytes.
External commands retain pending intents before IO so a lost reply can be retried
with its original command identity. Receipt replay still rechecks current authority.
A stale prepared manifest requires a new reviewed command pair; old successful
receipts are never rewritten to describe a different archive.

Historical activation serializes canonical call ownership with native reservations.
Duplicate batches do not undo corrections. Unknown imported money blocks budget
admission; unknown tokens remain visible. Current historical charges enter the
instance budget, while live workflow token limits retain their workflow semantics.
Quota checks run transactionally; changing only the resource component cannot create
another account allowance. Identity and historical row ceilings remain after prune.

The recovery authority is administered outside the engine database and retains
monotonic epochs and accepted submission witnesses. It closes before restore.
A forgotten witnessed submission is never treated as new work. Host verification
must prove external writers fenced, sessions stopped, missing interval reconciled,
and authoritative counter/fence floors. Missing usage is imported as canonical calls,
not an aggregate adjustment that could be charged again by later imports. Closed or
stale epochs suppress startup reconciliation and scheduled work. Reopen requires
matching evidence, a restarted process and a settled engine checkpoint. Replaying an
old reopen receipt cannot reopen a newer closure.

## Supported profile and remaining work

This slice qualifies PostgreSQL with a single coordinator owner and a **settled
checkpoint**. A restored active, cancelling, suspended or held/unreconciled checkpoint
remains blocked. W13 active-checkpoint reconciliation, arbitrary rollback detection
and HA remain open; W13 must not be marked wholly complete. The host must close every
affected protected namespace, stop original owners and independently fence actual
external workers. Restoring the authority with the engine invalidates the guarantee.
Production Airlock/provider rollback verification requires its own deployment fixture.

W12 accepted-command/witness expiry remains open. Compact tombstones preserve replay
safety and enforce finite admission ceilings instead of silently forgetting effects.
Archive object/temporary-file garbage collection, total physical database byte quotas,
large-history archive streaming and larger restore/import profiles remain explicit
follow-ups. Application/pricing/Stripe semantics stay outside Loom.

Current bounds: one archive has at most 10,000 records/16 MiB encoded data, each object
and manifest at most 4 MiB; one import has at most 4,096 rows in 64 chunks of at most
64 rows; corrections have at most 32 entries per call. A restore proof has at most
128 known calls and 64 lease floors. Retention sweeps inspect at most eight workflows.
The local file adapter qualifies interrupted process publication, not arbitrary
filesystem power-loss durability. S6 will qualify operational load/soak and service
release limits; no throughput or production recovery-time promise is inferred here.

## Qualification

Candidate product source SHA-256:
`cbfc7d606d63b18230457e1bca08e82c74425edd4601965d78dbe0df3463cca2`.
The Git base revision alone does not identify the uncommitted implementation.
Qualification scripts compare source identity before and after; Markdown and reports
under `docs/` are excluded from the product fingerprint.

The lifecycle runner is `python3 scripts/check_lifecycle.py --output <new-directory>`.
It creates two owned disposable databases, keeps the authority database intact, and
uses `pg_dump`/drop/recreate/`pg_restore` for an actual engine database rollback.
Four fresh VMs run seed, newer independent effects, restore/reconcile, and reopen.
Two applications retain isolated history; four external effects occur exactly once;
missing calls and resumed imports yield 15 historical units and 21 total known units.
Old receiver grants are rejected, counters advance, forgotten submission replay is
blocked, and replay of an old reopen command cannot reopen a later closure.

The lifecycle HTTP tests cover snapshot preservation and archived replay, corrupted
objects, lost publication replies, retained sessions, cross-scope reads, revocation,
account quotas across resource names, unknown budget admission, chunk replay,
corrections, native/import identity collisions in both directions, concurrent import
activation and bounded retention sweeps. Dashboard regression includes clearing loaded
archive data when remote access is revoked. Schema 9 → 13 qualification backfills
account scope without decoding arbitrary host payloads or creating unknown atoms.

Retained evidence:

- [Lifecycle report](../../internal/qualification/s5/lifecycle-report.json): 11 lifecycle/contract
  tests and the four-VM, two-database restore rehearsal passed, including cleanup.
  Full logs and the dump checksum are under `/tmp/loom-s5-qualified-lifecycle-3/`.
- [HTTP report](../../internal/qualification/s5/http-report.json): 92 HTTP tests, nine Airlock
  integration tests, schema 9 → 13 upgrade, three fresh-VM pool recovery phases and
  disposable database cleanup passed. Logs: `/tmp/loom-s5-qualified-http-3/`.
- [Cold-process report](../../internal/qualification/s5/cold-process-report.json): seven service
  VMs and ten worker VMs passed crash/replay, cancellation, worker presence/tracing,
  bounded loops/accounting and durable signal scenarios.
- [Local checks](../../internal/qualification/s5/local-checks.json): 112 dashboard tests, four
  independent-client tests, architecture boundaries, formatting, Python syntax,
  OpenAPI freshness and 3.1 validation of 91 operations, and whitespace checks passed.

- [PostgreSQL report](../../internal/qualification/s5/postgres-report.json): 199 native tests,
  81 SDK tests (two skipped), four foundation tests, seven storage tests, engine
  transaction/recovery checks, fresh-VM and payload checks passed. Disposable
  database cleanup passed. Full logs: `/tmp/loom-s5-qualified-engine-3/`.

All final product qualification reports identify the same unchanged source candidate.
The native PostgreSQL phase took 519.93 seconds and the SDK phase 77.98 seconds
in this run; these are fixture measurements, not service performance guarantees.
