# Loom v0.5.0 platform qualification — 12 December 2026

The release candidate is `b589ffab`; the release commit adds only this record. Reports
carry the source digest of that tree (`66c877a4…`, from `scripts/check_d3_release.py`),
which leaves documentation out. The functional release command
(`scripts/check_postgres_release.py`) passed end to end on that exact source in one run,
with no gate carried over from an earlier attempt.

## Evidence

| Boundary | Result |
| --- | --- |
| Toolchain, architecture, whitespace, clean native build/Xref, six format scopes | Passed |
| Native contract tests | 37 passed |
| Dashboard components / PostgreSQL host tests | 136 / 205 passed; retention 2 passed separately |
| Dashboard browser / timeline browser (Chromium 149) | 49 / 11 checks passed |
| Dashboard Git consumer, packaged release and release boot | Passed |
| PostgreSQL native workflows | 200 passed |
| PostgreSQL store / engine / fresh VM / payloads | 8 / 2 / 1 / 5 passed |
| Elixir SDK on PostgreSQL | 543 passed; 2 skipped (effects and outbox modules, run in their gates) |
| Effects / durable outbox | 9 / 21 native passed; SDK 485 passed, 1 outbox boundary passed |
| Remote host / Loom Code | 14 / 78 passed; release checks passed |
| Embedded path and Git consumers | Passed, including release boots and abrupt-halt recovery |
| Elixir SDK in memory | 484 passed; 6 skipped, 55 excluded (database-gated) |
| Python / JavaScript / Go SDKs against a live service | 102 / 130 passed, 0 skipped / all packages passed |
| Server / client / authoring contracts | 232 / 8 / 7 passed; 22 server exclusions (database-gated) |
| Server on PostgreSQL | 249 passed, 5 excluded |
| Durable server with the server, workers and database killed (`scripts/check_durable_server.py`) | 21 scenarios on the release (one in a browser, one an upgrade from v0.4.0 in the middle of a run), 19 on the Docker image |

All PostgreSQL gates use `postgres:18.6` in runner-owned disposable containers,
each with a recorded successful cleanup. The [release report](release-report.json)
names every gate; per-gate reports are [dashboard](dashboard-report.json),
[engine](engine-report.json), [effects](effects-report.json),
[outbox](outbox-report.json), [remote](remote-report.json),
[Loom Code](code-report.json) and [embedded](embedded-report.json).
[Browser](dashboard-browser.json) and [timeline](dashboard-timeline-browser.json)
reports enumerate their checks. The [evidence index](evidence-index.json) holds
the hash of every retained report and of all 176 raw logs.

Every change in this release was also tested by CI on its pull request (#1 to #9),
including the PostgreSQL engine runner.

## Corrections found during qualification

Product:

- **Runs without a budget could not be archived** (found while building rolling
  retention). Their unmeasured charge counted as unknown, so `archive_prepare` refused
  every such run as `archive_unsettled`. Regression tests: `retention_test.exs` in
  `loom_elixir` and `loom_server`.

Checks and tests:

- A test counted 27 lifecycle actions; retention adds a 28th.
- `journal_spawn_test` signalled a step before it waited and failed now and then in CI;
  it now uses `wait_ms`.
- The first release attempt stopped at its formatting gate: the example dashboard host's
  fetched dependencies were older than its lock file on the qualification machine. After
  `mix deps.get` (no lock change) the second attempt passed. The first run of the
  language harness skipped the AI adapter tests, whose libraries had been removed from
  the machine; with `ai` 7.1.5 and `openai-agents` 0.27.0 installed, all passed.
- `scripts/check_postgres_server.py` stopped the server's HTTP suite at its five-minute
  limit; the suite has grown. Run on its own against PostgreSQL it passed (249 tests, in
  under six minutes with compilation). The limit is raised after this release.

## Scope and environment

Elixir 1.20.4, OTP 29 and PostgreSQL 18.6 on one Linux machine. Minimum supported
versions (Elixir 1.17 / OTP 27) are declared but not separately qualified. Workers,
model providers and coding agents are local deterministic fixtures; no paid
provider call was made. The arm64 image is built by the release workflow on GitHub's
arm64 runners and was not run on this machine. The Airlock adapter's contract tests need
a separate Airlock checkout and were not rerun for this release. HA evidence is
unchanged from v0.1.0 and keeps its limits. See the
[release notes](../../../releases/v0.5.0.md).

Raw evidence stays on the qualification machine: logs, disposable credentials and
certificates stay local; their hashes are in the index.
