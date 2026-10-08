# Proposed PG-6 query projection change

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../README.md) and
> [current status and roadmap](../internal/roadmap.md). Original evidence and limits remain below.

Status: **schema 9 and explicit larger-cohort limits are implemented locally and
under validation**. The user authorized schema 9 by requesting completion of PG-6,
and separately approved larger-cohort limits with resource validation. The decoding
cache and detail-page freshness display below remain proposed and unapplied.

## Measured problem

The persistent PostgreSQL development probe with 1,000 Studio runs, 100 excluded
Review runs, four SDK readers and no browser viewers failed its query gates:

| Complete SDK call | Observed p95 | Required p95 |
| --- | ---: | ---: |
| List, execution and usage | 4,108 ms | <2,000 ms |
| Finish history | 2,093 ms | <2,000 ms |

Completion p95 was 1,216 ms, maximum offered-start lag 1 ms, and pool checkout p95
3.1 ms. This isolates the immediate problem to collection reads rather than producer
admission or checkout contention. Evidence: `/tmp/loom-pg6-load-dev-4/server.json`.
This was a 20-second development probe, not the 60-minute qualification. It measured
the batched scope check but predates the session-setting batch optimization.

Collection queries currently fetch and decode full canonical workflow and attempt
records, including input/output payloads and command/effect evidence that these
views do not consume. The default/public 10,000-row scan limit also prevents the
larger qualification cohorts; compact projections alone will not close PG-6.4.

## Proposed additive schema 9

Add nullable `query_payload bytea` columns to `loom.workflows` and `loom.attempts`,
with the existing 4 MiB per-value ceiling. Do not change existing payloads, keys,
indexes, records or receipts. No Mnesia data transfer is involved.

Every normal write would store its full authoritative record and a compact read
projection in the same transaction. Existing rows with a null projection would
continue to use the original payload until rewritten. Migration remains an explicit
administrative action; runtime startup still requires the exact compatible schema.
All schema-version checks, fixture expectations and documentation would move to 9.

The private workflow projection would retain identity, scope, revision, timestamps,
name/version metadata, host run identity, step identities/kinds/operation versions,
step states and task IDs. It would omit input/output data and command receipts.
The attempt projection would retain the fields used by usage/reservation views,
including status, budget decisions, verified usage and correction values, capacity
admission and presence of dispatch intent. It would omit operation payloads,
external references, receipts and unrelated evidence.

New private store functions would serve collection reads from these projections.
Existing full-record APIs would keep their current semantics. Workflow execution,
command decisions, detailed snapshots, replay, restore and effect verification
would continue reading authoritative records. Scope rechecks and per-workflow host
authorization would remain in place, outside retryable SQL callbacks.

## Review and validation requirements

The main risk is projection drift: omitting a field consumed by a query could
produce incorrect totals or status. A migration also changes the required runtime
schema, so older binaries must not be restarted against schema 9. Keep a validated
backup and use the existing forward-only deployment procedure.

Before acceptance, test full-record/projection parity for workflow summaries,
history, execution counts, usage corrections and outstanding reservations; mixed
old/new rows; transaction rollback; foreign-scope and denied workflows; and schema
8-to-9 upgrade. Run the native SQL/SDK query matrix and restore/failure drills.
Then measure again without changing the predeclared limits. Larger cohorts still
require a separately verified bounded-query implementation rather than silently
raising scan limits or accepting truncated totals.

## Remaining public-query bound — authorization requested

Schema 9 implementation is now authorized by the user's instruction to finish all
remaining PG-6 work. Its compact read columns are implemented locally. A separate
automatic review initially rejected raising the public query bounds. The user then
explicitly approved larger-cohort limits with resource validation; those options
and trusted dashboard configuration are now implemented, retaining 10,000 defaults.

The required 100,000-run cohort cannot be queried under that public cap. Even the
1,000-run soak grows beyond 10,000 records after 37.5 minutes at four new runs per
second. Restricting the query's time range would omit retained history and would
not satisfy the fixed acceptance workload.

The concrete extension proposed for approval is:

- Keep the default workflow and attempt scan limits at 10,000 and preserve explicit
  lower-limit errors. Permit callers to opt into limits up to 200,000; 200,001 must
  still be rejected. Return no partial totals on overflow.
- Add an explicit execution-step scan limit with a 10,000 default and a 200,000
  maximum. Keep the 256 operation-group and 256 KiB response limits unchanged.
- Let trusted dashboard host configuration opt into these limits and 50-row pages.
  Keep existing dashboard defaults. Browser parameters cannot change these limits.
- Preserve scope isolation and per-workflow authorization. Use compact reads and
  bounded query workers/batches as needed to meet the existing memory/latency gates.
- Add boundary/default/overflow/authorization tests, then measure all fixed tiers.
  No acceptance latency, memory, connection or storage budget is increased.

The risk is resource exhaustion from larger authorized queries. Passing validation
requires resource bounds and actual measurements; exposing a larger accepted number
alone does not qualify any tier. The approved extension is now undergoing validation.

## Pure decoding cache proposal — authorization requested

The user explicitly approved the larger-cohort limits with resource validation.
Those options and a bounded collection worker are now implemented locally.
Automatic review separately rejected the following cache and detail-page changes;
neither has been applied.

The proposed cache holds only pure decoded records, keyed by SHA-256 of their exact
stored bytes. Each query still reads its entire scoped membership and content hashes
from PostgreSQL in its current repeatable-read transaction. A cache miss fetches
and decodes the bytes from that same snapshot. Per-workflow policy still runs on
every call, outside the SQL transaction. No authorization, counts, query responses
or scope membership are cached. Owner loss destroys the owner-lifetime ETS table.
An atomic byte reservation caps cache insertions at 512 MiB per SQL instance; the
existing 64 MiB query-transfer limit, worker heap/deadline and all qualification
memory budgets remain in force. A full cache simply declines new entries.

This would avoid repeatedly transferring and decoding unchanged retained records.
Tests must prove that same-revision content changes, scope changes, deletions,
rollbacks, denied workflows, owner loss and cold restart still return current
SQL-selected state. Cache hits are never evidence that a row exists or is readable.
The primary risk is incorrectly wiring this optimization into snapshot or lifetime
handling; all native SQL parity and failure tests must pass before qualification.

The separate detail-page proposal displays **Last checked** after a successful
authorized refresh, distinct from the workflow's last mutation time. Completed
runs currently become static and the fixed browser patch-count check can fail even
when polling is healthy. Showing actual observation freshness gives operators a
visible indication that their connection and authorized reads are still working.
It must clear with the rest of the view on authorization failure and must never
advance on a failed query. It does not alter workflow state or acceptance gates.

## Validation and sizing update

The approved projection/limit implementation has passed the native PostgreSQL
engine and SDK matrix, dashboard component tests, and explicit worker cancellation,
heap-limit and pre-decode SQL byte-limit tests. The completed small end-to-end
load/reconcile/restart/restore probe is `/tmp/loom-pg6-harness-6/report.json`.
These are development checks, not evidence that the fixed workload tiers passed.

A representative current workflow projection is 598 bytes. At the 100k tier's
114,400 primary workload records after one hour, that can exceed the 64 MiB
transfer guard. A separately tested draft encodes the lowercase hexadecimal digest
in engine IDs as bytes, reducing this representative row to 460 bytes while
preserving arbitrary binary IDs and decoding the earlier positional format. This
is an encoding refinement to the approved projections, not a cache; the guard is
unchanged. It passed isolated parity/round-trip tests and is now applied locally, retaining
read compatibility with the earlier positional format. The consolidated checks
are being rerun against this candidate.
