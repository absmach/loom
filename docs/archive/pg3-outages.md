# PG-3: unavailable primary and uncertain command replies

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../README.md) and
> [current status and roadmap](../internal/roadmap.md). Original evidence and limits remain below.

**Historical slice record.** The later [PG-3 qualification](pg3-qualification.md)
consolidates the final acceptance, schema 7, transaction/error audit and evidence.
Remaining-gate statements below describe this slice's original checkpoint.

This slice covers engine behavior when database connections disappear and when a
command loses its response after PostgreSQL has committed. PG-3 remains open for
the remaining transaction/error audit, accepted payload maxima and combined phase
qualification. No SQL schema, live dashboard storage or operation contract changes.

## Public behavior

All public Control API calls now mark a caught process exit or call timeout as
`{error, #{schema_version => 1, code => unavailable, durability => unknown}}`.
The marker is conservative: it means the boundary cannot determine whether the
command committed, not that a write definitely happened. Even a stopped instance
can receive this result. This applies to PostgreSQL, Mnesia and ETS because a
service can lose its reply after a write on any backend.

Query API exits still return ordinary `unavailable`. Directly observed PostgreSQL
COMMIT ambiguity retains `durability => unknown`. Known operational errors retain
their existing mapping, and programmer errors still raise. No API boundary retries
a command or invokes an operation callback automatically.

Keep the exact original command ID and payload. After restoring service, inspect
its retained result where available, or replay that exact command through its
existing idempotency contract. A timeout does not cancel the service's work. Do
not substitute a new command ID to resolve an uncertain outcome. Normal receipt
retention and authorization rules still apply.

## Real fault coverage

The engine profile uses a separate loopback PostgreSQL protocol proxy, connected
only to its disposable test database. It recognizes a single armed synthetic
command ID in a Bind frame, withholds the subsequent COMMIT response, and records
a fault only after PostgreSQL sends successful COMMIT and ReadyForQuery. It never
logs protocol payloads or passwords. Fault controls bind to an ephemeral loopback
port and exist only for the lifetime of the qualification process.

Three cases use the real `set_capacity` Control API:

1. Kill the capacity service after confirmed COMMIT, before acknowledgement.
2. Kill the caller at that point; the service continues until the connection closes.
3. Wait for the real ten-second public call timeout after confirmed COMMIT.

Service loss and timeout return the explicit unknown-durability marker. The dead
caller receives no result. After normal service recovery, all three cases verify
revision 1 and its receipt, apply revision 2, then replay the original command.
The exact original receipt returns and revision 2 remains intact. This exercises
both retained identity and protection against reapplying an older setting.

A separate outage case starts a blocked local operation, closes every engine
connection through the proxy and refuses replacement connections. It verifies:

- The instance and local worker stop; the host's temporary child stays stopped.
- Queries and commands fail explicitly, and stale store writes are rejected.
- Pool startup fails while the database endpoint is unreachable.
- Restoring connectivity alone does not restart the instance.
- Explicit pool/instance restart advances the owner epoch, retains the submitted
  workflow and suspends its interrupted work without invoking the operation again.
- The submission attempted during the outage created no additional workflow.

This is a client connectivity outage against a running PostgreSQL primary. It is
not a PostgreSQL server crash, disk failure, promotion/failover or remote-effect
fencing qualification. Those broader operating scenarios retain their planned
phase gates. Caller-process loss cannot itself return an error to the dead caller.

## Reproduce

On the qualified Linux workstation, with Docker and the existing PostgreSQL
fixture prerequisites:

```sh
taskset -c 1-4 env ERL_FLAGS='+S 4:4 +sbt db' \
  python3 scripts/check_postgres_engine.py --output /tmp/loom-pg3-outages-check
```

Use a new output directory. The profile runs foundation, store, native engine,
fresh-VM recovery, native PostgreSQL parity and SDK checks. Its report requires
exactly one dropped store COMMIT acknowledgement and three held engine COMMIT
acknowledgements. It removes its own Docker project and volumes. No model calls
or live preview data are involved.

## Qualification evidence

The initial `/tmp/loom-pg3-outage-1` run hit the engine test's 120-second limit
while recovering a service through the new proxy. Small protocol frames incurred
artificial TCP buffering delays. Enabling TCP_NODELAY on the proxy's two sockets
removed that overhead; no production timeout or test deadline was increased.
On the revised source, `/tmp/loom-pg3-outage-2` passed the engine stage in **17.03
seconds**, recording exactly **three** held, confirmed COMMIT replies. Fresh-VM
recovery passed in **3.73 seconds**. The failed initial report is retained.

The full PostgreSQL profile passed on source SHA-256
`e5542ef11e365d023c83616c2580f4746c6a1feb0c6e07ef7526e67059cace4b`:
foundation/store/engine/fresh-VM checks, **176 native parity tests** with **170
PostgreSQL instance starts** (335.38 seconds), and all **39 SDK tests** (11.06
seconds). The store proxy observed exactly one intentionally dropped COMMIT reply.
Explicit Mnesia/direct ETS fixtures retain their original backends. Evidence:
`/tmp/loom-pg3-outage-2/report.json`.

The release regression then exposed a sample-host export bug: identical retained
reports could serialize atom-keyed maps in a different order in another VM.
`/tmp/loom-pg3-outage-release/host_restore.log` retains the failure, and
`/tmp/loom-outage-restore-diagnostic.log` confirms equal decoded JSON but swapped
`step_id`/`attempt_id` key order. `DashboardHost.Artifacts` now sorts rendered JSON
keys recursively before producing bytes and SHA-256. Report content is unchanged;
newly generated export bytes use this deterministic ordering. This is the sample
host's generated report, not a native artifact storage or archival change.

The unchanged exact-byte restore assertions pass all five fresh-VM cases in
`/tmp/loom-outage-restore-fixed.log`. The only source change after PostgreSQL
qualification was this sample-host exporter. Core/store/SDK and PostgreSQL fixture
sources stayed unchanged. The affected host suite and outstanding release stages
are recorded separately in `/tmp/loom-pg3-outage-release-remaining/report.json`;
the original failed report is preserved, not relabeled as a pass.

The release continuation passed, including browser validation in **94.43 seconds**.
`/tmp/loom-pg3-outage-results.json` combines **29 qualified release stages** (577
suite tests and two fresh consumer tests) while retaining both source fingerprints
and the narrow exporter delta. Final fingerprint:
`57f5a45b63993f50073c125d57b60b8996ec1ccac0019db296595520990d964d`.
This component-scoped evidence does not close the final single-candidate PG-3 gate.

To reproduce the exporter regression check separately:

```sh
python3 scripts/check_host_restore.py
```

It runs five disposable Mnesia VMs and compares exact artifact bytes across backup,
restore and abrupt reopen. It also rejects corrupt and incomplete backups.
