# PG-4: PostgreSQL remote host integration

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../README.md) and
> [current status and roadmap](../internal/roadmap.md). Original evidence and limits remain below.

**Status:** the remote host example migration is complete. The
[dashboard PostgreSQL profile](pg4-dashboard-host.md) and
[embedded host/consumers](pg4-embedded-host.md) are qualified too, completing PG-4.
Existing Mnesia data and the live preview
are unchanged.

## Storage and execution

The sender stores workflow state and durable outbox entries in one PostgreSQL
database. The receiver uses a separate database for the schema-8 receiver identity,
effect ledger and host-owned document table. Startup checks explicitly migrated
schemas using runtime credentials; migration credentials are confined to fixture
setup. The receiver's document mutation uses `Loom.Effects.query/3` inside the
completion transaction. Document writes and completion receipts commit or roll
back together.

The authenticated loopback protocol retains its receiver pin, request nonce,
request digest, bounded frames and current authority checks. Receiver health now
queries its business table and verifies its durable identity. A missing pool or
changed identity cannot produce a healthy observation or a document write.
See the [example contract](../../examples/remote_host/README.md).

## Qualification

```sh
python3 scripts/check_remote_host.py --output /tmp/loom-remote-postgres-check
```

Use a new output directory. The runner provisions a unique disposable PostgreSQL
container, runs foundation checks, explicitly migrates four databases for integration
tests and recovery, compiles with warnings as errors, then runs:

- 14 integration tests covering authenticated inventory, inspection without delivery,
  settlement without automatic continuation, cancellation orderings, fresh authority,
  malformed/forged/stale frames, receiver pinning and bounded redelivery.
- Receiver pool loss/reopening while the sender database remains usable, replacement
  of the live ledger identity before delivery, and a rejected business write followed
  by successful retry and duplicate-delivery deduplication.
- Five sender VM boots and two receiver VM boots, with a lost reply after commit,
  durable cancellation, abrupt receiver exit, stable identity, supervised redelivery,
  explicit reconciliation and continuation. The final document has one write; the
  completed operation has two delivery attempts, while the cancelled operation has
  zero deliveries and one fence. All VMs assert that Mnesia is stopped.

The release runner invokes this qualification for its remote-host stage. Its other
hosts still use their staged backends; this is not the full PostgreSQL release gate.

## Evidence and limits

Passed 2026-09-24: `/tmp/loom-pg4-remote-continued-20260924/report.json`, source digest
`6d2a8f2368f130942fffc8f9fbe65268deb00d21e1ac438875da22add97b04a4`.
Foundation (4), remote integration (14), seven-VM recovery, unchanged-source check,
and container/volume cleanup passed.

Both databases share one disposable PostgreSQL primary. Stopping the receiver pool
tests connection-failure isolation, not a separate server outage. The fixture uses
tmpfs storage and does not qualify power loss, backup restoration or failover.
Offline migration of existing receiver IDs, receipts and business rows remains PG-5;
full PostgreSQL release, performance and restore qualification remains PG-6. The
loopback transport authenticates messages but does not encrypt them.
