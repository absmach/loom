# Proposed PG-6 query projection change

Status: **proposal only; schema migration and projection implementation have not
been applied**. Automatic approval review rejected the attempted implementation
as a production storage redesign outside its interpretation of the PG-6 authorization.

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
