# PG-3 indexed retry and reconciliation discovery

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../README.md) and
> [current status and roadmap](../internal/roadmap.md). Original evidence and limits remain below.

**Historical slice record.** The later [PG-3 qualification](pg3-qualification.md)
consolidates the final acceptance, schema 7, transaction/error audit and evidence.
Remaining-gate statements below describe this slice's original checkpoint.

This slice closes the two remaining whole-instance payload scans identified in the
[operational query audit](pg3-query-audit.md). PG-3 remains open for its transaction,
failure, fresh-VM and accepted-payload audit. It does not introduce retry policy,
remote callback replay, automatic failover or a dashboard cutover.

## Retry discovery

Workflow writes now project the timestamp of a `scheduled` delayed retry into the
existing `next_due_at_ms` column. Cancelling, starting, blocking or interrupting a
schedule clears the projection in the same transaction as its workflow payload.
The existing `workflows_due` index supplies the earliest 16 due workflows, ordered
by timestamp and byte-exact workflow ID. Equality with the current time is due.
The batch limit and tie-break order are unchanged.

Discovery completes its read before normal retry authorization and activation.
Each candidate still follows `fire_schedule`, including command identity, current
policy, current state, attempt limits, budget and deadline checks. Discovery does
not itself authorize work. Workflow status is not an extra SQL filter: an invalid
pending candidate still reaches the existing blocked-outcome handling.

## Interrupted checks

Attempt writes project whether reconciliation is `checking` and has a command ID.
This includes both inspection and effect cancellation, regardless of attempt
status, so usage-only checks are not lost. Startup reads keyset pages of 128 such
attempts through a partial index. A one-row lookahead supplies the next cursor.

Each page's read transaction ends before recovery records interruption. The write
rechecks the attempt and original command identity, preserving the existing
behavior if state has already changed. Clearing flags in earlier pages does not
skip later IDs. Recovery marks pending checks interrupted and retains cancellation
intent; it does not call inspect/cancel again. The eight-job runtime bound and
five-second callback timeout are unchanged.

## Schema 6 and upgrade

`0006_pending_work.sql` adds the reconciliation projection and partial index. Its
versioned `loom_pg_pending_v6` backfill fills workflows and attempts in pages of
128 inside the explicit migration transaction. It uses the existing workflow due
column/index. After backfill the reconciliation flag becomes mandatory.

The maintenance migration locks both tables against concurrent writers. A
malformed required payload aborts all updates, schema changes and the migration
receipt. Existing migration checksums and original payload bytes are unchanged.
The backfill selects only discovery fields from the tagged v1 envelope and creates
no host atoms. This does not replace the outstanding full-workflow fresh-VM audit.
Runtime startup does not perform migrations.

Non-PostgreSQL fixtures use the same private query contract with their existing
list-based storage during the transition. PostgreSQL never falls back to loading
an entire instance's workflow or attempt payloads for these paths.

## How to test

```sh
python3 scripts/check_postgres_engine.py --output /tmp/loom-pg3-pending-check
```

Use a fresh output directory and the pinned Docker/PostgreSQL and Erlang/Elixir
prerequisites. The command uses disposable databases and never contacts the live
preview or a model provider.

Store coverage includes 40 due candidates with tied timestamps and binary IDs,
inclusive due-time selection, cancellation, atomic rollback, 260 pending attempts,
changes to prior-page membership, cursor exhaustion, instance isolation, unrelated
poisoned payloads and index eligibility. Multi-page schema-5 upgrade coverage checks
rollback after a malformed late row, exact payload preservation and unknown host
atoms. The native parity suite adds explicit PostgreSQL instance restarts for a
scheduled retry, an in-flight inspection and an in-flight cancellation; the retry
runs once and interrupted checks never replay callbacks. These are same-VM instance
restart checks, not abrupt fresh-VM qualification or a throughput benchmark.

## Database qualification

`/tmp/loom-pg3-pending-1/report.json` passed on base `555208c` and source SHA-256
`996a566e07f20ffb7b294e78a1f90fbb465556fdb37c11081c46c32a32321d86`.
Foundation, store and engine checks passed, including schema-6 backfill/rollback
and one deliberately lost COMMIT reply. The expanded native suite passed **176
tests**; its harness recorded **170 PostgreSQL instance starts**. All **39 SDK
tests** passed. Explicit Mnesia and direct ETS fixtures keep their existing
backends, so these totals are not a claim that every fixture uses PostgreSQL.

The identical source passed all **29** existing release stages in
`/tmp/loom-pg3-pending-release/report.json`: **577 suite tests**, two fresh consumer
tests, restore/recovery, packages/releases and browser validation (93.81 seconds).
`/tmp/loom-pg3-pending-results.json` joins both passing reports. The release runner
uses its existing Mnesia/ETS host profile and is not a PostgreSQL dashboard
cutover qualification. Python syntax, changed Markdown links and diff checks pass.
No live data was migrated or seeded, and no provider was called.
