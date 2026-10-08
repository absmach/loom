# PG-1 qualification — PostgreSQL foundation

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../README.md) and
> [current status and roadmap](../internal/roadmap.md). Original evidence and limits remain below.

**Date:** 2026-09-22. **Scope:** native SQL foundations only. PostgreSQL is not yet
an enabled workflow backend. Mnesia remains the current runtime during the bounded
transition; PG-8 must remove it. The existing dashboard preview was not restarted,
migrated, seeded or otherwise changed by these checks.

## Candidate and evidence

Base revision: `f77fa9e0869a24f8e68b2885100f9056762e3420` plus the uncommitted PG-1 changes.
Foundation source fingerprint:
`ec6fcc388393709d5ee9038e0cec7650b51a16955d367d4a2526a6e0f8bace3e`.
The runner verifies that the fingerprint stays unchanged during its checks.

Real database evidence: `/tmp/loom-pg1-final-qualified/report.json` and adjacent logs.
PostgreSQL 18.6 image:
`postgres:18.6@sha256:86c951e05bf56c93d95d397747fb8820ac76cc3bedb78f43abd83eedbe3666ae`.
Driver/pool: `epgsql` 4.8.0 / `pooler` 1.7.0.
Toolchain: Erlang/OTP 29 (ERTS 17.0.1), Elixir 1.20.2, rebar3 3.27.0;
Docker 29.7.2 / Compose 5.5.0. Host: Linux x86_64,
Intel Core Ultra 9 185H, 22 logical CPUs, approximately 31 GiB RAM.
The fixture stores data in tmpfs; durable-media, restore and performance claims
require the later persistent-disk qualification.

## Checks

The foundation runner passed all three pure tests and its integrated real-database
scenario. That scenario checks the following behaviors:

| Area | Evidence |
| --- | --- |
| Migration | Empty schema rejected; injected mid-migration collision rolls back earlier DDL and metadata; four concurrent migrators converge; repeat migration/reopen succeeds. |
| Compatibility | Modified schema columns and migration checksums rejected; migration refuses drift; unknown migration version rejected. Pool startup rejects an absent schema. |
| Roles | Runtime role can read/write application data, but cannot create tables or mutate migration metadata; invalid role identifiers rejected. |
| Codec | Atom/binary keys, null/undefined, nested records, tuples, opaque binary/NUL and integer boundaries round-trip; malformed, oversized, deep, executable and unknown-atom input rejected. Encoded bytes survive an actual database round-trip. |
| TLS | Trusted CA plus matching hostname connects over TLS; mismatched hostname and untrusted CA fail without killing the caller. |
| Cancellation/timeouts | A long query times out; explicit driver cancellation stops a separately observed active query and leaves the session reusable. |
| Pool | Size-one pool enforces checkout timeout; leaked transactions/session settings are reset; SQL abort and callback exit roll back; killed borrower and server-terminated connection are replaced; no uncommitted owner epoch leaks into the next borrower. |
| Durability settings | Connections require a writable PostgreSQL 18 primary with fsync/full-page writes enabled and configure synchronous commit, statement/lock/transaction deadlines. |

The dependency probes found and corrected a pool timeout-unit mismatch and the
need to isolate `epgsql`'s linked startup during a TLS rejection. A fresh OTP 29
build emits an upstream deprecated-`catch` warning in `epgsql_sock.erl`; compilation
is recorded separately from Xref so its undefined-call gate remains strict. Expected injected
TLS/backend termination errors remain visible in the test log; the final result
must be read from the report and assertions, not inferred from an error-free log.

All 28 non-browser stages passed at `/tmp/loom-pg1-release-final/report.json`:
568 native/SDK/Code/dashboard/host suite tests, two independent consumer tests,
recovery/restore fixtures, fresh compilation/Xref, packaging and release checks.
That run's final browser stage could not launch because Playwright expected an
uninstalled Chromium build; it did not reach the dashboard assertions. The browser
stage passed separately (101.98 seconds) on the identical source fingerprint with the
installed Chromium binary at
`/home/user/.cache/ms-playwright/chromium-1234/chrome-linux64/chrome`.
Evidence: `/tmp/loom-pg1-browser-final/report.json`. Combined evidence index:
`/tmp/loom-pg1-results.json`. All 29 release gates passed across these two runs;
the initial launch failure is retained in its original report.

These regression checks validate current Mnesia behavior and package compatibility;
they cannot qualify PostgreSQL workflow execution before that backend exists. The fresh embedded release
check now also verifies inclusion of both pinned dependencies and the SQL migration
file/checksum in the packaged application's `priv` directory.

## Fixed later performance gates

These are pre-measurement PG-6 targets, not PG-1 results or supported capacity claims.
Use the same CPU/RAM host profile above, local persistent SSD storage, a single
PostgreSQL 18.6 primary with the required durability settings, pool size eight, and
one additional ownership connection per tested instance. Fix database
`shared_buffers=256MB`, `work_mem=8MB`, `max_connections=16` and a 2 GiB database
container memory limit for this measured profile. Record actual filesystem,
free space, competing load, CPU/memory limits and PostgreSQL settings with each run;
an incompatible machine/storage profile requires a separately identified result.

First reproduce [D4's exact workload and gates](design/dashboard-load-qualification.md).
Then extend retained primary history to 10,000 and 100,000 runs, with an additional
10% in the excluded scope. Fix one operation per primary run, 2 KiB input and 2 KiB
output payloads, one reported model identity, and the normal engine-emitted event
sequence; record the resulting per-run event/attempt/receipt counts. Run eight
viewers (six lists/two details), four SDK readers doing list/execution/usage/finish
history once per completed loop plus one-second delay, pages of 50, four workers,
and four offered new workflows per second with 750 ms operation time for 60 minutes.
The workload uses deterministic local fixtures and exact zero verified cost.

| Measure | 1,000 retained | 10,000 retained | 100,000 retained |
| --- | ---: | ---: | ---: |
| Full query p95 / p99 | <2 s / <5 s | <2 s / <5 s | <2 s / <5 s |
| Completion p95 / p99 | <5 s / <10 s | <5 s / <10 s | <5 s / <10 s |
| Pool checkout p95 / p99 | <100 / <500 ms | <100 / <500 ms | <100 / <500 ms |
| Ready after restart (including conservative recovery) | <15 s | <30 s | <120 s |
| Sampled total BEAM memory | <1 GiB | <2 GiB | <4 GiB |
| Database container memory | <2 GiB | <2 GiB | <2 GiB |
| Database size after soak | <1 GiB | <2 GiB | <8 GiB |
| WAL generated during 60-minute soak | <4 GiB | <4 GiB | <4 GiB |
| Runtime database connections per instance (pool plus owner) | ≤9 | ≤9 | ≤9 |

Retain D4's browser/search/mailbox and offered-start-lag gates. Report p95/p99 over
complete calls including retries/checkout; do not hide overload by dropping requests.
All submitted work and scoped totals must reconcile; no duplicate effects or missing
reports are allowed. Explain analyzed query plans and record lock/retry counts,
process growth, peak sampled resources and restore duration. Administrative tools
may use two separately counted connections. If a tier fails, report it as unqualified
and fix the relevant bound before claiming it; do not raise gates after measurement.

## Remaining boundary and reproduction

PG-2 implements the actual store, transaction contexts, serializable retries,
coherent snapshots, commit uncertainty and cross-VM ownership/fencing. PG-3 supplies
workflow/query parity; later phases cover helpers, offline migration, full
PostgreSQL release/backup/load qualification, cutover and Mnesia removal. These
are not implied by successful connectivity/schema tests.

Run the commands in [the disposable fixture guide](../../examples/postgres/README.md).
No paid model calls are involved. No new dashboard screen is expected in PG-1.
