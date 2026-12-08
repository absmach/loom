# Loom v0.4.0 platform qualification — 8 December 2026

The release candidate is `cbfea93`; the release commit adds only documentation. Reports
carry the source digest of that tree (`ffda8c7f…`, from `scripts/check_d3_release.py`),
which leaves documentation out. The functional release command
(`scripts/check_postgres_release.py`) passed end to end on that exact source in one run,
with no gate carried over from an earlier attempt.

## Evidence

| Boundary | Result |
| --- | --- |
| Toolchain, architecture, whitespace, clean native build/Xref, six format scopes | Passed |
| Native contract tests | 37 passed |
| Dashboard components / PostgreSQL host tests | 135 / 205 passed; retention 2 passed separately |
| Dashboard browser / timeline browser (Chromium 149) | 49 / 11 checks passed |
| Dashboard Git consumer, packaged release and release boot | Passed |
| PostgreSQL native workflows | 200 passed |
| PostgreSQL store / engine / fresh VM / payloads | 8 / 2 / 1 / 5 passed; the store tests upgrade 18 to 19 to 20 to 21 |
| Elixir SDK on PostgreSQL | 528 passed; 2 skipped (effects and outbox modules, run in their gates) |
| Effects / durable outbox | 9 / 21 native passed; SDK 472 passed, 1 outbox boundary passed |
| Remote host / Loom Code | 14 / 78 passed; release checks passed |
| Embedded path and Git consumers | Passed, including release boots and abrupt-halt recovery |
| Python / JavaScript / Go SDKs against a live service | 99 / 127 passed, 0 skipped / all packages passed |
| Server / durable server / client / authoring contracts | 229 / 12 / 6 / 7 passed; 20 server exclusions (database-gated) |
| Server on PostgreSQL | 244 passed, 5 excluded |
| Durable server with the server, workers and database killed (`scripts/check_durable_server.py`) | 20 scenarios on the release (one in a browser), 19 on the Docker image |
| Local Compose stack | Build, start, sample runs, sign-in, container recreation, a mounted folder, a browser session, and an upgrade in place from v0.3.1 (before `9f47674`, on the same content) |
| Authoring and deployment (`scripts/check_authoring.py --batch1`) | 57 steps passed (on `9f47674`) |
| Random scenarios | 30 in memory (80 actions), 12 on PostgreSQL (70 actions), no failure (on `95b7c81`) |

After `95b7c81` only tests, check scripts, one sentence of the dashboard and version
numbers changed.

All PostgreSQL gates use `postgres:18.6` in runner-owned disposable containers,
each with a recorded successful cleanup. The [release report](release-report.json)
names every gate; per-gate reports are [dashboard](dashboard-report.json),
[engine](engine-report.json), [effects](effects-report.json),
[outbox](outbox-report.json), [remote](remote-report.json),
[Loom Code](code-report.json) and [embedded](embedded-report.json).
[Browser](dashboard-browser.json) and [timeline](dashboard-timeline-browser.json)
reports enumerate their checks. The [evidence index](evidence-index.json) holds
the hash of every retained report and of all 176 raw logs.

## Corrections found during qualification

Product:

- **A full server failed runs (d507c02).** Of 100 runs submitted while no worker was
  free, 36 failed. Steps now wait for room. Regression tests: `capacity_wait_test.exs`.
- **Ended runs kept their processes (8f0069b, 4d8ec51).** They used memory and slowed
  commands until a restart. After 1,500 runs the server now has as many processes as at
  its start. Regression test: `run_process_test.exs`.
- **The dashboard compared attempts with `max_steps` (fda8b4e),** which no longer counts
  them.

Checks and tests:

- Two SDK tests and one browser check acted before a run or page was ready (2b800c0,
  504dd36), and a test's alert receiver did not confirm the alert (1e6da88).
- A native test expected an attempt that never started to use up `max_attempts` (fda8b4e).
- Two SDK tests were wrong on PostgreSQL, the embedded check expected schema 20, and the
  SDK suite had outgrown its time limit in two gates (acaeff3). The 31 tests of four SDK
  files that v0.3.1 also has took 29.4 seconds on both versions.

- The first run of the kill scenarios on the image failed in
  `call_finished_while_the_server_was_down`; the second passed. On a busy machine the
  server was ready 3.4 seconds after its start instead of 1.4, 0.9 seconds after the
  worker's lease had passed, so the call ran again, as documented. The scenario leaves too
  little room for a slow start. In 28 further kills the server was ready within 2.9 seconds.

Earlier attempts of the release command on `1e6da88` and `504dd36` failed for these
reasons; others were stopped because the machine ran out of memory. They are not
presented as passes in this record.

## Scope and environment

Elixir 1.20.4, OTP 29 and PostgreSQL 18.6 on one Linux machine. Minimum supported
versions (Elixir 1.17 / OTP 27) are declared but not separately qualified. Workers,
model providers and coding agents are local deterministic fixtures; no paid
provider call was made. The Airlock adapter's contract tests need a separate
Airlock checkout and were not rerun for this release. HA evidence is unchanged from
v0.1.0 and keeps its limits. See the [release notes](../../../releases/v0.4.0.md).

Raw evidence: `~/.cache/loom-release/run-0.4.0-1` on the qualification
machine. Logs, disposable credentials and certificates stay local; their hashes
are in the index.
