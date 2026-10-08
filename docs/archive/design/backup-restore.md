# Backup and restore qualification

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

Status: qualified D3 checkpoint, 2026-09-18, for a quiescent full backup of a single
local Mnesia node restored into a fresh directory under the same node identity.
This covers the scoped store and host effect fixture. It does not qualify an online
rollback, a partial/per-instance restore, standalone-to-scoped import, node renaming,
a distributed cluster or recovery of effects newer than the backup.

[Standalone import](standalone-import.md) has separate qualification. For instances
that have used it, include the fixed `loom_import_receipts` table in the full backup
and trusted inventory alongside the scoped records, counters and schema markers.
D4 store schema 4 additionally requires `loom_finish_index` and its per-instance
readiness marker. Schema-3 backups rebuild this index on opening; schema-4 restores
with missing readiness fail closed. See [finish-time upgrade/restore](finish-time-observability.md).
D4 store schema 3 also requires durable `loom_execution_index` ownership keys and
each instance's execution-index readiness marker. The schema-2 creation index
remains required as well. See [reservation upgrade/restore](reservation-observability.md).

D4 store schema 2 introduced the durable `loom_workflow_index` table and each
namespace's readiness marker. A schema-1 backup is indexed during startup with a
pre-migration backup; a missing index table/readiness marker in schema 2 fails closed. See the
[index migration contract](workflow-aggregates.md#store-schema-2-and-recovery).

D5 [worker controls](runtime-capacity.md) and
[outstanding-admission controls](runtime-outstanding-capacity.md), and
[budget controls](runtime-budget.md) now use schema 9
and store settings and receipts in the existing scoped-record table. Restore also
restores all three settings, including worker pause, closed admission and disabled
or finite budgets, alongside charges and reservations; boot
configuration does not override persisted values. Schema-4/5/6/7 backups upgrade with
a pre-migration backup. Existing index readiness markers remain required. Older
binaries reject schema 9. Earlier worker and outstanding-control records are preserved.


D5 [recurring schedules](recurring-schedules.md) add scoped templates, next-due cursors,
occurrence intents/history and command receipts in the same physical scoped-record
table. Schema 9 prevents older binaries from silently omitting schedule recovery.
Back them up together with workflows and counters; pause state survives restore.
An occurrence accepted after the backup can be lost just like any newer workflow
acknowledgement. The four-VM recurring fixture qualifies both submission crash
windows and restoration of the paused schedule and original occurrence identities.

## Recovery boundary

A workflow backup must travel with its command receipts, execution intents, event
history, activity, schema versions and counters. The host must preserve matching
business writes, effect receipts, cancellation fences and remote acknowledgements.
The qualification backs these up together in one Mnesia database. A host that keeps
some of them elsewhere needs its own coordinated snapshot and reconciliation plan.

The backup is a recovery point, not proof that all acknowledged work is recoverable.
Commands/effects after that point are outside this qualification. Restoring an older
counter or receipt set while newer external effects still exist can reuse identifiers
or lose a cancellation fence. Do not reopen admission in that situation until the
host reconciles the missing interval against an independent authoritative record.
A changed instance ID alone does not reconcile old external effects.

There is no engine-managed recovery epoch or durable delivery ledger outside the
restored database. No test here establishes safe rollback of a live production
instance to an arbitrary historical snapshot. Missing host evidence stays unknown;
it must not be reconstructed as success, cancellation or zero cost.

## Host procedure

1. Pause recurring schedules in every host-owned scope before backup and wait for
   their already claimed occurrences to resolve. Pausing stops future automatic
   claims, not pending submissions or existing workflows. Disable delayed-retry
   authority until the restored recovery point has been validated; a denied due
   check records a blocked retry requiring a fresh command. Hold recurring
   `run_schedule` and manual `trigger_schedule` authority closed during restore
   validation as well: saved pending occurrences can be processed during startup,
   before an operator can pause them in the dashboard. Denial can record a blocked
   occurrence and does not preserve it for later automatic retry. An already-created
   workflow may be observed and acknowledged without resubmission. To preserve a
   quiescent schedule checkpoint, back up paused schedules with no pending intents.
   Stop incoming submissions and operator commands. Drain or stop local workers,
   inspectors, scheduled fixture jobs and all writers to the host effect boundary.
   Fence or account for real external executors. Retain the current deployment's
   operation/policy versions, budget denomination and ceilings, node identity,
   credentials and database configuration alongside the recovery plan.
2. Stop the Loom/host supervision trees while leaving Mnesia available for backup.
   Verify that no remaining process can change the engine or associated host tables.
   Capture the table inventory and a trusted checkpoint manifest, including counters,
   schema versions and host receipt/fence tables. Protect the backup and manifest as
   private host data; they can contain inputs, outputs, opaque receipts and secrets.
3. Use `mnesia:backup/1` and require success. Retain the original database and the
   complete backup. Validate the artifact in an isolated fresh directory before
   relying on it. The qualified fixture uses `mnesia:install_fallback/2` with local
   scope and starts Mnesia to load it; fallback restoration requires the node to be
   a disk-resident node named in that backup. These are host-owned Mnesia operations,
   not Loom workflow commands. [Mnesia backup/fallback reference](https://www.erlang.org/doc/apps/mnesia/mnesia.html#install_fallback/2).
4. Before starting the host, check table definitions, indexes, storage types,
   inventory and checkpoint data against the manifest. Include every Loom instance
   sharing the scoped tables and every host receipt/fence table. An empty table
   recreated by application startup is not evidence that its backup was complete.
   Reject a missing/corrupt artifact or an incompatible schema; do not reset tables.
5. Start the compatible host configuration with external admission and automatic/
   manual schedule authority still closed. Check saved pause state, next-due cursors,
   occurrence history and receipts before explicitly resuming schedules. A resumed
   schedule applies skip/coalesce to time missed while paused; it can submit a due
   slot immediately. Worker pause or admission limit zero alone does not prevent
   schedule occurrence creation. Event retention does not prune these records.
   Confirm completed runs/approvals remain completed, interrupted runs recover to
   suspended, and original deadlines, attempt counts and charges are retained.
   Check current authority and scoped access. Replaying an accepted resume receipt
   must not restart work. Reconcile uncertain effects through current host evidence;
   use a fresh explicit continuation only when its normal eligibility checks pass.
6. Reopen admission only after the host has accounted for the backup's recovery
   interval and verified the restored effect boundary. Keep the original database
   and backup until the restore has been accepted under the host's retention policy.

The exact backup/restore calls are host administration. The qualification launcher
creates and owns all its temporary directories; it intentionally takes no production
database target. Mnesia backup APIs restore database contents, not a host deployment's
secrets, configuration, files, external jobs or missing post-backup history.

## Automated evidence

Run from the repository root:

```sh
python3 scripts/check_host_restore.py
rebar3 eunit
```

The host check launches five independent VMs using disposable directories and no
provider calls or HTTP server. Its restore is built from the backup artifact only;
the original database directory is not copied. Before host startup, every row and
relevant table property must exactly match the quiescent checkpoint. It then checks:

- Two instances and resources remain isolated, even with the same submission command.
  Their allocated-but-unused counter values survive; later IDs advance past them.
- Completed output and approval remain unchanged. Submission, approval, inspection,
  cancellation and continuation command receipts replay once; conflicting submission
  reuse rejects. Revoked native authorization also rejects receipt replay.
- A resumed workflow recovers suspended with its completed operations, continuation
  count and absolute deadline intact. A fresh continuation reaches the approval
  without a second operation attempt. Another VM reopens it after an abrupt exit
  and verifies the same conservative recovery behavior.
- Unknown work retains outstanding capacity and its budget reservation. Verified
  charges survive; a new operation is denied by the budget even with a free capacity
  slot. A lost remote acknowledgement can still be inspected using the restored host
  receipt, with one original attempt and verified usage.
- A restored cancellation fence rejects a late host commit. An unrelated host row
  and the fixture's persisted test receipt authority survive with their exact values.
- An invalid backup rejects at fallback installation. A backup deliberately missing
  the host receipt table fails inventory preflight while the host is still stopped.

The native store test separately restores actual version-zero and future-version
backup artifacts. Version-zero migration preserves records, command data, scopes and
counter high-water marks, creates a pre-migration backup and leaves another instance
unchanged. A restored unsupported future version refuses to open without resetting
its records. This is scoped-format migration, not import from standalone tables.

The native event-history fixture additionally restores a quiescent full backup with
pruned versioned events, archived command audit and two accounting corrections.
It preserves the exact cursor floor/pinned limit, original and effective charges,
command replay and a separate unknown reservation; admission remains blocked by
the retained charges. This closes the combined retention/accounting recovery check.

The fixture's persisted HMAC key is test infrastructure: the demo normally rotates
that key at startup. Production receipt authority remains the host's responsibility.
No dashboard behavior or runtime restore API is added by this checkpoint.

Current store schema 9 additionally fences older readers/writers that ignore
[host attempt-report revisions](attempt-reports.md). Existing logical records and
index versions are preserved; stop older writers before upgrading.
