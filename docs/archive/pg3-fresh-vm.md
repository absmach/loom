# PG-3 cold workflow recovery

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../README.md) and
> [current status and roadmap](../internal/roadmap.md). Original evidence and limits remain below.

**Historical slice record.** The later [PG-3 qualification](pg3-qualification.md)
consolidates the final acceptance, schema 7, transaction/error audit and evidence.
Remaining-gate statements below describe this slice's original checkpoint.

A separate-VM regression exposed a startup failure hidden by same-VM tests:
PostgreSQL retained valid workflow records, but recovery raised
`invalid_store_encoding` before their defining native modules had loaded.
The codec correctly refused atoms absent from the fresh VM's atom table.

## Fix and trust boundary

Before opening a PostgreSQL instance, `loom_pg_vocabulary:prepare/0` loads the
modules listed in the installed `loom_store` and `loom_core` application metadata.
This makes the shipped native vocabulary available before capacity initialization,
schedule validation, interrupted-check recovery or workflow discovery reads data.
The preparation runs outside storage transactions and before acquiring ownership.
Missing application metadata or modules fail startup with
`runtime_vocabulary_unavailable` instead of proceeding with a partial vocabulary.

The catalogue is trusted installed code, not database contents or the host's
operation registry. Preparation does not call host authorization or operation
callbacks, consult workflow definitions, start additional applications, or load
arbitrary module names taken from payloads. The current native modules have no
`on_load` callbacks. Future native `on_load` additions must preserve this bootstrap
boundary. ETS/Mnesia startup is unchanged.

The tagged v1 codec, SQL schema 6 and retained bytes are unchanged. Decoding still
uses `binary_to_existing_atom`; unknown atoms remain an error and are never
created from database values. Generic host payloads should use protocol binary
keys and values. A host-owned native atom outside Loom's shipped vocabulary must
already exist in the host runtime; bootstrap does not discover or trust it from
storage. Future removal of persisted native atoms still requires explicit
compatibility/migration handling, not unrestricted atom creation.

## Separate-VM regression

The database runner now has a distinct `fresh-vm` stage:

1. Start a producer VM with a minimal host and synthetic operations. Create a
   completed workflow with an approval receipt, a workflow waiting at its gate,
   and a running operation. Record attribution and a second, corrected usage
   report on the running attempt.
2. Persist a corpus containing every atom from the shipped native BEAM modules,
   plus a separate test record containing a producer-only host atom.
3. Kill the producer OS process with `SIGKILL`; do not run its normal shutdown.
4. Start a new VM with the same explicit PostgreSQL configuration. No producer
   module or workflow/assertion data is loaded/sent to it before startup. Verify
   the workflow module was initially unloaded and the unknown host atom absent.
5. Verify a higher ownership epoch, zero operation callbacks, completed snapshot
   and event preservation, suspended interrupted workflows, retained report
   history/measurements, and idempotent submission, gate and report receipts.
6. Decode/hash the native atom corpus before sending workflow query terms over
   RPC. The unknown-host record must fail decoding, and its atom must remain absent.

Using a separate recovery host matters: loading the producer's test module or
sending expected records over Erlang RPC would itself intern atoms and could
make a broken cold-start implementation pass.

This qualifies same-version engine cold startup and interrupted workflow recovery.
It does not establish cross-version import, backup restoration, host effects/outbox
migration, or arbitrary callback replay safety. Those retain their existing phase
boundaries. PG-3 remains open for the remaining operational failure matrix and
accepted payload maxima; see the [integration record](pg3-integration.md).

## How to test

```sh
taskset -c 1-4 env ERL_FLAGS='+S 4:4 +sbt db' \
  python3 scripts/check_postgres_engine.py --output /tmp/loom-pg3-fresh-check
```

Use a new output directory and the existing Docker/PostgreSQL and Erlang/Elixir
prerequisites. The recorded Linux correctness profile pins its test processes to
CPUs 1–4 (performance cores on this host) and uses four bound Erlang schedulers.
It does not change production settings, test deadlines, event counts or assertions. The
runner records the fresh-VM stage independently, then runs the
native parity and SDK suites. It owns disposable databases and its child VMs;
it makes no model calls and does not contact the live dashboard.

## Reproduction notes

`/tmp/loom-pg3-fresh-3/fresh-vm.log` records the pre-fix cold startup failure at
workflow recovery (`invalid_store_encoding`). The fixed fresh-VM stage passed in
`/tmp/loom-pg3-fresh-4`, but that full run crossed overnight host suspension and
was stopped; it is not passing qualification evidence. A clean default-scheduler
run in `/tmp/loom-pg3-fresh-5` passed cold recovery but failed the existing activity
burst deadline: 175 of 176 native tests passed. This host's default was 22 Erlang
schedulers. A four-scheduler repeat in `/tmp/loom-pg3-fresh-6` still failed the
burst and one deadline fixture (174 of 176 passed). An isolated comparison in
`/tmp/loom-pg-fresh-diagnostic` then passed the unchanged activity test against
both the committed bootstrap (81.752 seconds overall) and this bootstrap
(79.479 seconds overall), leaving little margin around its burst wait.
The pinned-core reproduction above preserves the burst's 1,023 emissions,
80-second wait and all correctness assertions. No production timeout
or PG-6 performance target has been relaxed.

## PostgreSQL qualification

The unchanged source passed `/tmp/loom-pg3-fresh-7/report.json` with the pinned
runtime command above. Source fingerprint:
`50662bdab97420a446c0790bda96ed0c69c1ab5d48a60dabb2d5ade1acc6810e`.
The fresh-VM stage passed in 3.50 seconds. All 176 native tests passed in 337.48
seconds with 170 PostgreSQL instance starts; all 39 SDK tests passed. The runner
also passed its foundation, store, engine fault and cleanup checks and observed
one deliberately lost COMMIT reply. The recorded timings are correctness-run
evidence, not the fixed PG-6 workload qualification or a general performance claim.

The unchanged source also passed 28 release stages in
`/tmp/loom-pg3-fresh-release/report.json`, including 577 suite tests and fresh
package consumers. That invocation's browser stage timed out waiting for a sample
approval gate; its report remains failed. The isolated browser retry passed in
100.27 seconds on a fresh host using the pinned test runtime, recorded in
`/tmp/loom-pg3-fresh-browser/report.json`. Together these provide all 29 release
stages on the same source. `/tmp/loom-pg3-fresh-results.json` joins those reports
without removing the failed attempts. See the [validation history](validation.md).
