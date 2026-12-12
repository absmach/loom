# Storage lifecycle

Loom supports verified archives, account retention quotas, historical accounting
imports and controlled restore on the current schema **21** runtime. `Loom.Lifecycle` exposes the native contract;
`Loom.Client.Lifecycle` exposes the same lifecycle contract (28 actions) over HTTP without an engine
dependency. Each HTTP action is `POST /v1/lifecycle/<action>` with a JSON object.
The [OpenAPI document](../packages/loom_server/priv/openapi.json) specifies request
schemas. Responses remain extensible projections.

## Authority and command identity

Credentials resolve the exact application/tenant/resource scope and actor. Bodies
cannot select either. Archive reads/listing accept application or operator roles;
imports, previews, history and corrections require accounting; other actions require
operator. Native policy separately checks `lifecycle_archive`, `lifecycle_accounting`,
`lifecycle_admin` or `lifecycle_recovery`, including on receipt replay. Restore
permission grants instance-wide recovery authority: delegate it only to the instance
operator. A verifier may reconcile multiple scopes in that instance.

Mutations require stable `command_id` values. Each scoped receipt binds action,
payload and actor ID. Replay an unknown outcome with exactly the same body and ID;
a changed body conflicts. Archive/restore persist pending intent before external
work. A receipt describes that command's outcome, not necessarily today's state:
read `status` or `restore_status` to inspect current state.

IDs are nonempty UTF-8 strings up to 256 bytes. Integer amounts and revisions are
nonnegative and at most 9,007,199,254,740,991. Digests are SHA-256 lowercase hexadecimal.
Native maps use atom keys and `:null`; HTTP uses string keys and JSON `null`.

## Configure archive storage and quotas

Add a trusted archive adapter to the instance:

```elixir
archive: %{module: :loom_archive_files, options: %{directory: "/var/lib/loom/archive"}}
```

A custom host adapter implements `put(hash, bytes, options)` returning `:ok`, and
`get(hash, options)` returning `{:ok, bytes}`. Publish immutable content addressed
objects, verify their hashes, and preserve them independently of the engine database.
No API command supplies filesystem paths or archive credentials.

The file adapter syncs a temporary file and publishes with an atomic hard link,
without overwriting an existing object. Interrupted/repeated publication is safe at
the process-crash boundary. It does not promise directory-fsync or power-loss
persistence on arbitrary filesystems. Qualify your storage and backup method before
production pruning. Temporary-file cleanup remains a host responsibility. Reviewed archive garbage
collection and permanent identity expiry are supported through the
[service operations runbook](service-operations.md#retire-identities-and-clean-archives);
they are explicit operations, not an automatic consequence of archiving.

`policy_get` takes `{}`. `policy_set` takes all of:

| Field | Default | Accepted bounds |
| --- | --- | --- |
| `command_id`, `expected_revision` | Required for writes | Stable ID, current revision |
| `min_age_ms` | 86,400,000 | 0–315,360,000,000 |
| `max_workflows` | 100,000 | 0–1,000,000 |
| `max_hot_workflows` | 10,000 | 0–1,000,000 |
| `max_history_rows` | 10,000 | 0–1,000,000 |
| `max_lifecycle_rows` | 100,000 | 100–1,000,000 |

Quotas aggregate application+tenant across resources. Changing a resource name cannot
bypass an account ceiling. Lowering a limit drains naturally; it deletes nothing.
Archiving frees hot-workflow quota but retains workflow identity quota. Exact accepted
submission replay remains valid even when new admission is blocked. Lifecycle
administration can raise limits; recovery commands are exempt from lifecycle receipt
quota so an exhausted account cannot prevent closing/reconciling the instance.
Separate recovery-authority capacity also bounds accepted submission witnesses.

These controls bound the covered record families, not every database table or total
physical bytes. Per-record and per-workflow limits apply in addition. The [recorded service qualification](archive/design/s6-service-release.md) covers
a bounded workload; measure practical storage and latency for your deployment.

## Archive, verify, then prune

Only terminal workflows old enough under current policy qualify. Held reservations,
unknown/unverified positive charges, unsettled calls, pending notifications and
unstopped external sessions block archival. Archive preparation exports a coherent
bundle, publishes and reads back every object, then verifies that the database rows
still match. Pruning checks those objects and current rows again in a transaction.

```elixir
alias Loom.Client.Lifecycle
{:ok, snapshot} = Loom.Client.get(client, workflow_id)
prepare = %{"command_id" => "archive-request-1", "workflow_id" => workflow_id,
            "expected_revision" => snapshot["revision"]}
{:ok, archive} = Lifecycle.archive_prepare(operator_client, prepare)
prune = Map.merge(prepare, %{"command_id" => "prune-request-1",
                            "manifest_digest" => archive["manifest_digest"]})
{:ok, %{"state" => "pruned"}} = Lifecycle.archive_prune(operator_client, prune)
{:ok, retained} = Lifecycle.archive_read(client, %{"workflow_id" => workflow_id})
```

The archive contains lossless native records and a public base workflow snapshot.
The snapshot omits the ordinary `get` response's derived `parent_run` decoration.
Prune removes hot payload/history while retaining compact workflow/task/attempt
identities, charge/call evidence and session identity. It stops the terminal
coordinator. Normal commands and worker redelivery cannot reopen the archived run;
`get` reports `archived`, and identical original submission still returns its ID.
Missing or corrupted objects block pruning and archived reads.

One export is limited to 10,000 records, 16 MiB total encoded records, and 4 MiB per
object/manifest. Larger runs fail explicitly. Native archive decoding requires
compatible engine/host atoms and versions; it is not a portable executable import.
If evidence changes after prepare, prune refuses it. Inspect the new evidence and
use a new reviewed prepare/prune pair; replaying an old successful prepare returns
its original manifest receipt.

`archive_list` and `retention_candidates` take `after_id` (initially `""`) and
`limit` (1–32). `next_after: null` ends a scan. Candidate pages may be empty while
still returning a cursor because they scan workflow identities, including ineligible
rows. Candidates are provisional; prepare/prune perform the complete safety checks.

`Loom.Client.Retention.sweep(client, cursor \\ "")` inspects at most eight workflows,
uses stable workflow/revision-derived command IDs and returns per-workflow outcomes
plus `next_after`. Persist the cursor in a normal scheduled maintenance workflow or
job receipt. Review errors and start another scan after completion. A stale successful
prepare requires the explicit review/new-command path above. No background production
pruner is enabled merely by starting Loom.

## Rolling retention

`retention_expire` deletes finished runs older than the policy's `min_age_ms`, in an
open namespace: at most `limit` (1 to 8) a call, children before their parents,
scanning run IDs after `after_id`; `next_after` says where the next call resumes, and
is null when the scan is done. It needs `lifecycle_admin`, and PostgreSQL. A run the
archive would refuse (see above) waits for a later call. With an archive configured,
only runs archived and pruned are deleted, and their archives stay readable.

A deleted run reads as not found, and a repeated submission starts it again. Its
charges stay counted in the accounting history. An instance with an independent
recovery authority refuses it (`recovery_configured`).

The durable server runs it in the background when `LOOM_RETENTION_DAYS` is set: it
sets the policy's age to that many days, archives and prunes first when
`LOOM_ARCHIVE_DIR` is set, and repeats every five minutes.

## Historical accounting

Imports record historical usage without starting workflows. Source and unit version
are immutable provenance; amounts must already be expressed in Loom microunits/token
units. Loom does not apply pricing, exchange rates or Stripe settlement.

| Action | Required fields |
| --- | --- |
| `import_open` | `command_id`, `batch_id`, `source`, `unit_version`, `expected_rows` |
| `import_chunk` | `command_id`, `batch_id`, `chunk_id`, `rows` |
| `import_preview` | `batch_id` |
| `import_activate` | `command_id`, `batch_id`, reviewed `digest` |
| `history_correct` | `command_id`, `call_id`, `expected_revision`, `microunits`, `tokens`, `receipt_ref` |
| `history_list` | `after_id`, `limit` |

Each row has exactly `call_id`, `microunits`, `tokens`, `receipt_ref`. Amounts may be
null; null is unknown, never zero. Batches hold 1–4,096 rows, chunks 1–64 rows, at
most 64 chunks. Chunk IDs bind their exact rows. Preview reports received count,
completeness, digest, new/duplicate calls and conflicts. Activation checks the digest,
completeness, all conflicts and quotas atomically. Concurrent compatible activation
charges a canonical scoped call only once. Conflicting provenance or an existing
native call prevents activation; an imported call cannot later be reserved natively.

Activated money contributes to instance budget admission; staged rows do not.
Unknown imported money blocks new budget admission. Historical tokens are retained
for reporting; live workflow token budgets remain associated with their workflows.
Corrections preserve original provenance and append actor/time/previous-value evidence,
with at most 32 corrections per call. Duplicate imports compare original provenance,
so they do not undo later corrections. Public history hides raw receipt references.

## Controlled restore

This is an opt-in, single-owner, **settled-checkpoint** profile. The tested backup
contains no active, cancelling or suspended workflow and no held/unreconciled attempt.
Reopening other checkpoints remains blocked; arbitrary online rollback, active-checkpoint
reconciliation and multi-node failover are not qualified by this slice.

Before first protected use, explicitly migrate a **different database**, grant its
runtime role, start its pool, and initialize its authority:

```elixir
recovery = %{module: :loom_recovery_pg,
  options: %{pool: authority_pool, verifier: MyApp.RestoreEvidence,
             verifier_options: %{receivers: receiver_config}}}
{:ok, _} = Loom.RecoveryAuthority.initialize("my-instance", 100_000, recovery.options)
# Add recovery: recovery to the PostgreSQL instance options.
```

Initialization is idempotent and never resets an existing epoch. Boot rejects the
built-in adapter pointing at a database with the engine database's name. The host
must ensure actual independence, including custom adapters, aliases, credentials,
backup policy and access control. **Never restore the authority with the engine.**
Enabling protection on an existing nonempty instance requires explicit recovery;
it is not silently enrolled. If the authority is unavailable or its epoch differs,
new execution, dispatch, usage reservation, resource acquisition and scheduled work
remain blocked. Reads and evidence/cleanup paths remain available.

The authority preserves monotonic epochs and witnesses accepted submission IDs
before engine creation. An independently witnessed submission absent from the
restored engine returns `recovery_required` instead of executing again. An interrupted
first submission can therefore require investigation even if no effect actually ran.
No automatic witness expiry or reset is offered.

1. Read `restore_status` (`{}`) and close **every affected protected namespace** with
   `restore_begin` (`command_id`, `expected_epoch`). The independent authority closes
   and advances its epoch. Fence external receivers, stop sessions and stop original
   engine owners. A closed authority alone cannot revoke an already issued external
   effect grant; receiver enforcement remains essential.
2. Restore only the engine database into the controlled deployment and migrate it to
   the compatible schema (15 for the current runtime). Retain the independent authority, archive bytes and provider/receiver
   evidence. Startup sees a closed/stale epoch and suppresses automatic reconciliation
   and schedule execution.
3. Have the trusted host verifier audit the missing interval, receiver fencing and
   stopped sessions. Call `restore_reconcile` with `command_id`, `expected_epoch`
   (the new epoch) and `receipt_ref` referring to that evidence. Caller assertions are
   insufficient: the configured verifier must return verified evidence.
4. Reconcile raises local counter/fence floors, marks corresponding old leases
   released, and records missing canonical calls with provenance atomically. Known
   total usage must cover the verified minimum. Unknowns, conflicting calls and busy
   checkpoints remain closed. Already imported missing calls are never charged twice.
5. Restart the engine process to bind the reconciled epoch, then call `restore_open`
   with a new command ID and the same epoch/evidence reference. Reopen checks local
   evidence, restart and readiness before the independent epoch transition. Read
   `restore_status` afterward. Old reopen receipt replay cannot reopen a newer closure.

The verifier implements `verify_recovery(instance_id, epoch, receipt_ref, options)`
and returns `{:ok, proof}` with:

- `receipt_ref`, `external_writers_fenced: true`, `sessions_stopped: true`,
  `missing_interval_reconciled: true`;
- `counter_floor` covering all externally exposed allocated IDs and
  `minimum_microunits` covering known charges;
- `lease_floors`: at most 64 exact `scope`, `resource_id`, positive `fence` maps;
- `usage_rows`: at most 128 maps with exact scope, source, unit version, canonical
  call ID, known microunits/tokens and receipt reference.

Derive proof from independently retained receipts and receiver state. The reference
fixture is [the four-VM restore rehearsal](../packages/loom_server/scripts/qualify_lifecycle_restore.exs).
It uses a real dump/drop/recreate/restore of the owned engine database against newer
independent effects; it does not exercise a production model provider or Airlock
session rollback. More than 128 missing calls or 64 resource floors requires a future
larger-profile recovery design, not guessed summaries or omitted evidence.

## Observations and errors

`status` (`{}`) returns account policy/quota usage, exact-scope storage and accounting
counts, native plus historical charges, unknown/held indicators, first 32 batch
summaries and adapter configuration flags. `archive_list` and `history_list` page
through complete scoped history. `/storage` in the dashboard displays these read-only
views and recovery status; HTTP hosts can supply the resolver's `lifecycle_read/3`.

Typical responses: 403 authority denied, 404 absent/cross-scope target, 409 archived,
stale revision, unsettled archive, import conflict or recovery precondition, and 429
quota exceeded. `call_conflict` on native reservation retains its existing 422 contract.
Other validation/adapter failures follow the service error envelope; inspect the
machine-readable `error.code`. Never treat an error/timeout as proof of no prior write.

## Active recovery and retirement

The current runtime also supports explicit
active-checkpoint closeout, independent permanent namespace retirement, safe
identity expiry, and reviewed resumable archive GC. The complete lifecycle API contains 28 operations. See the [service operations
runbook](service-operations.md) for the newer contract and limits.
