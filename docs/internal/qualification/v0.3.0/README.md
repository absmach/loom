# Loom v0.3.0 platform qualification — 6 December 2026

The release candidate is `817d2e0` plus the version bumps of the release commit.
Reports carry the source digest of that working tree (`335039cf…`, from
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
| PostgreSQL store / engine / fresh VM / payloads | 8 / 2 / 1 / 5 passed |
| Elixir SDK on PostgreSQL | 456 passed; 2 skipped (effects and outbox modules, run in their gates) |
| Effects / durable outbox | 9 / 21 native passed; SDK 404 passed, 1 outbox boundary passed |
| Remote host / Loom Code | 14 / 78 passed; release checks passed |
| Embedded path and Git consumers | Passed, including release boots and abrupt-halt recovery |
| Python / JavaScript / Go SDKs against a live service | 95 / 124 passed, 0 skipped / all packages passed |
| AI adapters with real libraries | Vercel AI SDK 7.1 with `@ai-sdk/mcp` 2.0; openai-agents 0.26.2 |
| Server / client / authoring contracts | 196 / 6 / 7 passed; 20 server exclusions (database-gated) |
| Elixir SDK on ETS | 403 passed, 5 skipped (before the version bump, on `817d2e0`) |
| Documentation | 223 files, 0 link errors |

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

One product defect was found and fixed; the rest were tests or runners:

- **Capacity manager under overload (product, 817d2e0).** The PostgreSQL overload
  test left one of 40 runs suspended. The capacity manager, which admits every
  step, wrote a history note to the store before replying; under overload that
  write waited longer than its callers' 5 s call timeout, a run's scheduler
  crashed and restart recovery suspended the run. The notes are now written by
  their own process. Regression test: `loom_capacity_notes_tests`; the overload
  test then passed four times in a row on its own and in the final run.
- **Stale expectation (2bea955).** The outstanding recovery test still expected
  an attempt inspected as safe to repeat to hold its slot, which 8e5ff2b
  deliberately releases.
- **Fixture race (b225d98).** Dependency timing tests wrote runs to the store
  while the instance's start recovery could still be scanning; recovery took them
  for runs left by a restart and suspended them. The fixture helper now waits for
  recovery, as commands do. The race also existed on v0.2.0's tests; an extra
  recovery query made it frequent.
- **Browser check (bde02dc).** A schedule start that fell on a whole minute was
  rejected by Playwright's fill, since Chromium drops `:00` seconds from a
  `datetime-local` value (one run in sixty).
- **Environment.** Several attempts were stopped by the memory watchdog when other
  applications left too little memory, and one by an operating system upgrade
  (Erlang/OTP 29.0.6 to 29.1.1) during the run. One attempt timed out the
  dashboard discovery test under heavy machine load (load average about 9); it
  passed in every later run.

Failed attempts are retained locally; this record does not present them as passes.

## Scope and environment

Elixir 1.20.4, OTP 29 and PostgreSQL 18.6 on one Linux machine. Minimum supported
versions (Elixir 1.17 / OTP 27) are declared but not separately qualified. Workers,
model providers and coding agents are local deterministic fixtures; no paid
provider call was made. The Airlock adapter's contract tests need a separate
Airlock checkout and were not rerun for this release. HA evidence is unchanged from
v0.1.0 and keeps its limits. See the [release notes](../../../releases/v0.3.0.md).

Raw evidence: `~/.cache/loom-release/run-0.3.0-final-1` on the qualification
machine. Logs, disposable credentials and certificates stay local; their hashes
are in the index.
