# Offline standalone-to-scoped import

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

**Implemented:** 2026-09-18. This is bounded host administration for generic
standalone Mnesia records. It copies a supported source into an empty scoped
instance without changing identities or dispatching work. It is not an online
migration, a coding-product conversion, an identity rename or an arbitrary backup
restore. The host remains responsible for stopping all writers.

## Supported source and destination

The source is the currently running, host-configured local Mnesia database with
`disc_copies`, `set` tables. Required tables are `loom_engine_projects`,
`loom_engine_tasks`, `loom_engine_executions`, `loom_engine_events`,
`loom_engine_notifications`, `loom_engine_cost_ledger` and `loom_mnesia_counters`.
`loom_engine_activity` is optional for older layouts. Missing required tables
reject; startup does not recreate a missing source as an empty table.

Current generic record layouts and the pre-extraction generic project/task/execution
tuple layouts are supported. Pre-extraction rows must contain no product-specific
state in discarded fields. Generic context, definition and submission contracts must
validate; ownership and operation identities must correlate. Nonempty unknown legacy
tables, malformed layouts, orphan records and unsupported cost-ledger data reject.
Empty retired product tables may remain untouched.

Every source project must already have generic workflow metadata with the exact
requested instance ID and scope. Workflow IDs must match the original submission
identity. Mixed instances/scopes reject as a whole. No partial selection, scope
assignment or rewriting of signed receipts is performed. Historical coding projects
without generic metadata require a product-specific migration using their compatible
original deployment; retain that database and its backups.

The destination must have no records and no allocated counter values. An empty
instance with a supported schema (1..7) and counter zero is allowed. Once the
capacity owner has initialized its persisted settings, that destination is no longer
empty; import before starting the destination instance. Unsupported target schema
versions reject. Other scoped instances and unrelated host tables are untouched.

Bounds are 10,000 source rows and 64 MiB of encoded source row data, including
counter rows. Larger imports require a separately designed migration process.
This implementation does not stream partially committed batches.

## Public host procedure

The SDK exposes `Loom.Import.preview/2` and `Loom.Import.apply/3`; native callers
use `loom_import:preview/2` and `loom_import:apply/3`. These functions are trusted
host administration, not permission-checked Control API commands. Do not expose
them directly through a product route or to a model. Preview returns identity,
counts, a counter floor and a source digest, without stored credentials, operation
receipts, inputs or outputs.

1. Stop submissions and operator commands. Resolve/cancel pending delayed retry
   schedules in the original deployment; imports containing pending schedules reject.
   Stop all standalone services, Loom instances and other writers to the source,
   destination and host effect boundary. Fence or account for external workers.
2. Start only Mnesia with the original node identity and directory. Keep compatible
   operation/policy code, current authority and matching host effect receipts/fences
   available. Functions neither start Mnesia nor change its configuration.
3. Preview the exact identity, review the summary and pass its digest to apply:

   ```elixir
   scope = %{application: "my-product", tenant: "tenant-1", resource: "resource-1"}
   {:ok, preview} = Loom.Import.preview("original-instance-id", scope)
   {:ok, receipt} = Loom.Import.apply("original-instance-id", scope, preview.digest)
   ```

4. Retain the receipt and its `backup_path`. The backup is a full Mnesia backup
   made before import writes. It can contain private host data and must remain under
   host access and retention policy. External databases, files and remote executors
   need their own matching recovery procedure.
5. Start the compatible embedded host with admission closed. Normal recovery keeps
   completed work and suspends interrupted work without replay. Inspect outputs,
   deadlines, pending reservations and scoped access before reopening admission.
   Use normal authorized reconciliation/continuation when appropriate.
6. Keep the source tables unchanged for retention and repeatability, and permanently
   retire their old writers. Running the old standalone application again would
   create a second scheduling owner; the importer cannot fence arbitrary host code.

Nested transactions reject. Quiescence is a host precondition, not an engine-enforced
maintenance lock. Transactional rechecks detect source changes and serialize competing
imports; they do not make arbitrary dirty writes or online migration supported.

## Atomicity, provenance and recovery

Apply verifies the preview digest, requires a successful backup, initializes fixed
destination infrastructure and rereads the exact source under transaction locks.
It commits all normalized records, the counter floor and one import receipt in a
synchronous Mnesia transaction, flushing the local log before acknowledgement.
Failure can leave empty infrastructure or an unused backup, but no partial imported
records, advanced import counter or successful receipt.

The counter floor is the maximum of the original global counter and retained event,
execution, notification and cost IDs. Allocated-but-unused values are preserved.
Histories, commands, gate evidence, attempt reservations/usage, outputs, activity
and supported legacy cost-ledger values are copied without reinterpretation. Missing
evidence remains missing; a legacy numeric cost is not converted into a verified
microunit receipt. New budget admission still fails closed on unknown history.

The fixed `loom_import_receipts` table stores one receipt per destination instance,
including source digest, counts, counter floor, backup path and import time. Include
this table in future full backups and inventory checks. Retain it while the source
can be presented again. For unchanged source/digest, applying again returns the
original receipt even after destination progress; it never copies old records over
new state. A changed source fails rather than incrementally importing it. The receipt
records migration provenance, not permission to execute an operation.

The durability profile is one local node with an intact Mnesia directory. Source
identity, host receipt authority and operation compatibility are preserved, not
re-established by the import. Distributed failover, power loss and effects newer
than a restored backup are outside this qualification.

## Qualification

Run `rebar3 eunit --module=loom_import_tests` for the focused suite. It covers current
and pre-extraction layouts, immutable source, scoped reads, preserved budgets/costs
and command replay, revoked access, counter repair, duplicate/concurrent imports,
target collisions, future target schemas, stale source digests, backup failure,
transaction rollback, row bounds, pending schedules and unsupported/orphan data.

Four disposable VMs import and abruptly exit, reopen and exercise normal recovery,
restore the actual pre-import backup into a fresh directory and import again, then
restore a post-import backup and verify the original import receipt still replays.
The fixture checks preserved host evidence and records any accidental operation
invocation. Transaction failure after staged import writes proves rollback; the
existing store crash fixture separately qualifies abrupt interruption of the same
Mnesia transaction primitive. No provider, network executor or live dashboard is
required for this host administration checkpoint.
