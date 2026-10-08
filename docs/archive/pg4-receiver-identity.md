# PG-4: durable PostgreSQL receiver identity

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../README.md) and
> [current status and roadmap](../internal/roadmap.md). Original evidence and limits remain below.

**Status:** receiver identity helper and its qualification are complete.
The [embedded host/consumer checkpoint](pg4-embedded-host.md) now completes PG-4. The
[remote host migration](pg4-remote-host.md) and
[dashboard PostgreSQL profile](pg4-dashboard-host.md) are now qualified.
The live preview and existing Mnesia data are unchanged.

## Contract and schema upgrade

Schema **8** adds `loom.receiver_identities`, keyed by the effect namespace with a
foreign key to its receipt ledger. IDs retain the remote example's existing
`receiver-` plus 32 lowercase hexadecimal characters format. They identify a ledger
incarnation, not a process, hostname, port, signing key or workflow instance owner.
The same receipt namespace in a separate database receives a different random ID.

Migrations 1–7 remain unchanged. Migration 8 is additive and deliberately creates
no identities for existing ledgers. Upgrade explicitly with the migration role,
then reapply runtime grants before starting a pool. Current binaries reject schema
7 at startup; older binaries reject the additional migration. This change does not
migrate Mnesia data or change the public operation protocol version.

`Loom.Effects.open_receiver({:postgres, pool, namespace}, limit)` creates or reopens
a namespace and its durable identity in one transaction. Concurrent starts converge
on the same ID. New identity generation is allowed only when both the retained count
and the receipt table show an empty namespace. A populated namespace without an ID
returns `receiver_identity_missing`: offline migration must import the original
receiver identity together with its documents and receipts. Automatic adoption would
silently assign a new identity to old evidence.

The returned effect handle pins the ID. Acceptance, inspection, completion,
cancellation, fencing and `receiver_identity(handle)` all check it while holding
the namespace lock. A shared lock on the identity row spans the same transaction,
so even an administrative replacement cannot occur between verification and receipt
commit. Changed IDs return `receiver_changed`; missing IDs return
`receiver_identity_missing`; callbacks are not invoked in either case. A plain
local effect handle cannot access a namespace that has a receiver identity.

Namespace and identity creation commit together. An uncertain creation COMMIT
returns `durability_unknown`; reopening recovers the committed identity instead of
rotating it. Identity values and receipts must be backed up and restored together.
Restoring an old backup with the same ID can still lose deduplication evidence;
identity pinning does not qualify stale-backup recovery or make external effects
exactly once.

Signing secrets, credentials and current authorization stay host-owned. The ID is
not authentication. Remote transport must still authenticate the receiver and check
its pinned identity; outbox destinations must not silently switch to a replacement
ledger. There is no online identity rotation or automatic Mnesia import API here.

## SDK use

```elixir
{:ok, effects} = Loom.Effects.open_receiver({:postgres, receiver_pool, "documents-v1"}, 4096)
{:ok, receiver_id} = Loom.Effects.receiver_identity(effects)

# Advertise/pin receiver_id through the host's authenticated transport configuration.
# Verify incoming receiver IDs before accepting a request.
{:ok, _accepted} = Loom.Effects.accept(effects, envelope)
Loom.Effects.complete(effects, envelope, fn tx ->
  {:ok, 1} = Loom.Effects.query(tx,
    "UPDATE public.documents SET published = true WHERE id = $1", [document_id])
  %{"published" => true}
end)
```

The [remote example](../../examples/remote_host/README.md) now uses this helper for
its identity and receipts, with PostgreSQL startup, business rows, health checks
and qualification scripts. Its authentication and identity-pinning protocol is
preserved.

## How to test

From the repository root, using a new output directory:

```sh
ERL_FLAGS='+S 4:4' python3 scripts/check_postgres_outbox.py \
  --output /tmp/loom-pg4-receiver-check
```

The runner creates isolated databases, including a schema-7 upgrade fixture, and
removes its containers/volumes afterward. It never changes the preview or contacts
a model provider. Nine receiver-specific cases cover:

- Stable identity and receipt lifecycle across pool reopening.
- Concurrent initialization of one namespace.
- Missing/replaced identity rejection on every effect action, without callbacks.
- A replacement blocked until an active completion transaction finishes.
- Rejection of unpinned local handles and automatic adoption of populated ledgers.
- Independent identities for separate databases.
- An additive schema-7 upgrade preserving the exact existing receipt bytes.
- A withheld, confirmed creation COMMIT followed by recovery of the same ID.

The existing four-VM outbox fixture now pins the receiver identity as its destination.
It queues work, crashes after the receiver commits, recovers and verifies again from
fresh VMs. A changed identity would prevent the existing delivery from being sent.
The SDK test also uses the pinned receiver helper across independent databases.
The combined proxy must observe five withheld COMMIT replies: four outbox mutations
and one receiver initialization.

## Retained evidence

Passed 2026-09-24: `/tmp/loom-pg4-identity-1/report.json`, source digest
`6f462f73b8346298dcfaabd0f9d9b9cfa1fcd261fc669c99bebc998b3cd7e670`.
The runner passed foundation (4), store (8), effects (9) and combined outbox/identity
(21) tests. SDK stages exercised 41 distinct tests; the outbox test is skipped in
the first stage until its separate databases exist, then run in the final stage.
The proxy recorded five withheld confirmed COMMIT replies. Fresh-VM recovery,
container/volume cleanup and unchanged-source checks passed.

`/tmp/loom-pg4-identity-package.log` records successful fresh path and Git-pinned
SDK consumers, with two consumer tests and two existing Mnesia release boots. Its
isolated snapshot is `8657942a4296ef9ba17df01dbca59e2f4a69ee2e`; the packaged migration
manifest includes version 8. This verifies migration packaging and preserves the
staged embedded example. It is not the full PostgreSQL release qualification,
which remains PG-6.
