# Loom v0.2.0 platform qualification — 3 December 2026

The release candidate is the parent of the release commit (`c1ebe97`) plus the
qualification corrections and version bumps listed below. Reports carry the source
digest of that working tree (`aa23dd7a…`, from `scripts/check_d3_release.py`);
documentation is excluded from the digest. The final functional release command
(`scripts/check_postgres_release.py`) passed end to end on that exact source in one
run, with no gate carried over from an earlier attempt.

## Evidence

| Boundary | Result |
| --- | --- |
| Toolchain, architecture, whitespace, clean native build/Xref, six format scopes | Passed |
| Native contract tests | 37 passed |
| Dashboard components / PostgreSQL host tests | 134 / 205 passed; retention 2 passed separately |
| Dashboard browser / timeline browser (Chromium 149) | 49 / 11 checks passed |
| Dashboard Git consumer, packaged release and release boot | Passed |
| PostgreSQL native workflows | 200 passed |
| PostgreSQL store / engine / fresh VM / payloads | 7 / 2 / 1 / 5 passed |
| Elixir SDK on PostgreSQL | 374 passed; 2 skipped (effects and outbox modules, run in their gates) |
| Effects / durable outbox | 9 / 21 native passed; SDK 335 passed, 1 outbox boundary passed |
| Remote host / Loom Code | 14 / 78 passed; release checks passed |
| Embedded path and Git consumers | Passed, including four release boots and abrupt-halt recovery |
| Python / JavaScript / Go SDKs against a live service | 94 / 123 passed, 0 skipped / all packages passed |
| AI adapters with real libraries | Vercel AI SDK 7 with `@ai-sdk/mcp`; openai-agents 0.26.2 |
| Server / client / authoring contracts | 195 / 6 / 7 passed; 20 server exclusions (database-gated) |
| Documentation | 220 files, 2401 local links, 0 errors |

All PostgreSQL gates use `postgres:18.6@sha256:86c951e0…` in runner-owned
disposable containers, each with a recorded successful cleanup. The
[release report](release-report.json) names every gate; per-gate reports are
[dashboard](dashboard-report.json), [engine](engine-report.json),
[effects](effects-report.json), [outbox](outbox-report.json),
[remote](remote-report.json), [Loom Code](code-report.json) and
[embedded](embedded-report.json). [Browser](dashboard-browser.json) and
[timeline](dashboard-timeline-browser.json) reports enumerate their checks. The
[evidence index](evidence-index.json) holds the hash of every retained report and
of all 176 raw logs.

## Corrections found during qualification

No product code changed. Every failure was a test or runner that predated a
deliberate behaviour change, or the machine itself:

- **Restart recovery expectations.** Since automatic restart recovery (ff4710e) a
  run with nothing in flight keeps its state after a restart, and only runs with
  an in-flight attempt that is unsafe to repeat are suspended. Several probes still
  expected every active run to be suspended. Host qualification scripts now set
  `LOOM_RESTART_RECOVERY=explicit` where they test the explicit path (c1ebe97);
  `loom_pg_fresh_tests` and the embedded release probe now assert the default:
  the gate run stays `waiting_for_approval`, the run with an embedded in-flight
  attempt is suspended.
- **Schema manifest.** The embedded release probe required migrations 1–15; it
  now requires exactly 1–18 and still verifies every packaged SQL checksum.
- **Mobile navigation.** At 390 px the dashboard sidebar is closed behind "Open
  navigation", so the current Capacity link is in the page but hidden. The browser
  check now waits for it attached and for the execution page's own back link.
- **SDK suite duration.** The Elixir SDK suite grew from 89 to 374 PostgreSQL
  tests and takes about 363 s; its runner limit was 300 s. The limit is now 1200 s,
  and a timed-out step now keeps the output it printed.
- **Environment.** Playwright's pinned Chromium download fails on this machine;
  the run used the installed Chromium 149 via `CHROMIUM_PATH`. One attempt was
  stopped by a laptop suspend (PostgreSQL ownership lease lapsed); later runs held
  a `systemd-inhibit` sleep lock. One attempt was stopped by the memory watchdog
  when other applications left too little memory.

Failed attempts are retained locally; this record does not present them as passes.

## Scope and environment

Elixir 1.20.4, OTP 29 and PostgreSQL 18.6 on one Linux machine. Minimum supported
versions (Elixir 1.17 / OTP 27) are declared but not separately qualified. Workers,
model providers and coding agents are local deterministic fixtures; no paid
provider call was made. The Airlock adapter's contract tests need a separate
Airlock checkout and were not rerun for this release. HA evidence is unchanged from
v0.1.0 and keeps its limits. See the [release notes](../../../releases/v0.2.0.md).

Raw evidence: `~/.cache/loom-release/run9` on the qualification machine. Logs,
disposable credentials and certificates stay local; their hashes are in the index.
