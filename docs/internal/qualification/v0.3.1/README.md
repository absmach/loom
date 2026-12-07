# Loom v0.3.1 platform qualification — 7 December 2026

The release candidate is `26e035e` plus the version bumps of the release commit.
Reports carry the source digest of that working tree (`c4ce90be…`, from
`scripts/check_d3_release.py`); documentation is excluded from the digest. The
final functional release command (`scripts/check_postgres_release.py`) passed end
to end on that exact source in one run, with no gate carried over from an earlier
attempt.

## Evidence

| Boundary | Result |
| --- | --- |
| Toolchain, architecture, whitespace, clean native build/Xref, six format scopes | Passed |
| Native contract tests | 37 passed |
| Dashboard components / PostgreSQL host tests | 135 / 205 passed; retention 2 passed separately |
| Dashboard browser / timeline browser (Chromium 149) | 49 / 11 checks passed |
| Dashboard Git consumer, packaged release and release boot | Passed |
| PostgreSQL native workflows | 200 passed |
| PostgreSQL store / engine / fresh VM / payloads | 8 / 2 / 1 / 5 passed; the store tests upgrade 18 to 19 to 20 |
| Elixir SDK on PostgreSQL | 479 passed; 2 skipped (effects and outbox modules, run in their gates) |
| Effects / durable outbox | 9 / 21 native passed; SDK 425 passed, 1 outbox boundary passed |
| Remote host / Loom Code | 14 / 78 passed; release checks passed |
| Embedded path and Git consumers | Passed, including release boots and abrupt-halt recovery |
| Python / JavaScript / Go SDKs against a live service | 95 / 124 passed, 0 skipped / all packages passed |
| AI adapters with real libraries | Vercel AI SDK 7.1 with `@ai-sdk/mcp` 2.0; openai-agents 0.26.2 |
| Server / client / authoring contracts | 196 / 6 / 7 passed; 20 server exclusions (database-gated) |
| Elixir SDK on ETS | 424 passed, 5 skipped |
| Random scenarios that replace a run in progress (`LOOM_FUZZ_FLOW=cancel_in_progress`) | 96 on ETS (80 actions), 18 on PostgreSQL (70 actions); no failure (before the version bump, on `26e035e`) |
| Documentation | 225 files, 0 link errors |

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

- **Events delivered to the wrong wait (product, 26e035e).** The scenario tester
  (seed 257336369) found a step resumed by an event that matched its earlier,
  timed-out wait. Reviewing the same code showed that on PostgreSQL a `wait_any`
  ending on its timeout could erase the watch another run was recording.
  Regression tests: `event_wait_test.exs`.
- **Skipping time before a timer is armed (product, development clock only,
  948be03).** Found by a server test that failed once. Regression test:
  `clock_test.exs`.
- **Budget reservation of an inspected attempt (tester, ca97937).** Seed 535649496
  reported a reservation kept after an inspection that said nothing about cost.
  That is the documented rule: missing evidence is unknown usage, not zero. The
  tester's operation now reports its cost, and a test shows that an inspection
  settles the reservation after the run ended.
- **Stale expectation (bdda687).** The embedded release check expected schema 18,
  which failed an earlier attempt on `15894ef`.

An outstanding slot reported as leaked once before v0.3.0 (seed 920474056, log not
retained) was not reproduced by these scenarios. v0.3.0 fixed two leaks of that
kind; that they explain the report is not proven.

Failed attempts are not presented as passes in this record.

## Scope and environment

Elixir 1.20.4, OTP 29 and PostgreSQL 18.6 on one Linux machine. Minimum supported
versions (Elixir 1.17 / OTP 27) are declared but not separately qualified. Workers,
model providers and coding agents are local deterministic fixtures; no paid
provider call was made. The Airlock adapter's contract tests need a separate
Airlock checkout and were not rerun for this release. HA evidence is unchanged from
v0.1.0 and keeps its limits. See the [release notes](../../../releases/v0.3.1.md).

Raw evidence: `~/.cache/loom-release/run-0.3.1-final-1` on the qualification
machine. Logs, disposable credentials and certificates stay local; their hashes
are in the index.
