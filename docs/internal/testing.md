# Testing

Choose the smallest check that can detect the behavior you changed. Ordinary work
does not require a full release matrix, long workload tiers or live provider calls.
This page describes current commands; dated D/PG reports retain historical scenarios.

<a id="elixir-sdk-and-consumer-checks"></a>

## Fast local checks

From the repository root:

```sh
python3 scripts/check_docs.py
python3 scripts/check_architecture.py
git diff --check
rebar3 eunit --module=loom_protocol_tests,loom_job_sup_tests,loom_query_projection_tests,loom_store_generic_tests
```

These check local documentation links, architectural boundaries and selected pure native contracts. They do
not establish durable PostgreSQL integration. Many native workflow recovery tests
need the engine runner's pool fixture; bare `rebar3 eunit` is not its replacement.

From the owning Mix project, run only the affected file when that is sufficient:

```sh
(cd packages/loom_elixir && mix test test/storage_contract_test.exs)
(cd packages/loom_server && mix test)
(cd packages/loom_code && mix test test/cli_agent_test.exs)
(cd packages/loom_dashboard && mix test test/graph_test.exs)
(cd examples/embedded_host && mix test)
```

The SDK/coding suites use explicit ETS for ordinary fixtures; database-only cases
are enabled by their PostgreSQL harness. Loom Code's process tests need Linux and
the compiled guard. Component tests do not establish authenticated LiveView host
behavior. Embedded example tests default to ETS; dashboard host tests require a
configured migrated PostgreSQL database.

For documentation examples:

```sh
(cd packages/loom_elixir && mix run ../../docs/examples/first_workflow.exs)
```

This tutorial checks submission, dependency output, gate approval and exact replay
without database or provider calls. Check relative links and code examples when
editing docs; do not rerun release qualification for prose changes.

## Continuous integration

`.github/workflows/ci.yml` is disabled on GitHub to save Actions minutes; re-enable it
with `gh workflow enable CI -R absmach/loom`. When enabled, it runs on every push to
`main` and on pull requests:

| Job | Runs |
| --- | --- |
| Docs, architecture and native contracts | `check_docs.py`, `check_architecture.py` and the fast eunit modules above |
| `mix test` (one job per package) | `loom_elixir`, `loom_server`, `loom_dashboard`, `loom_authoring`, `loom_client` on ETS |
| Python and JavaScript SDKs | unit tests on Python 3.9, then `check_python_worker.py` |
| PostgreSQL engine runner | `check_postgres_engine.py` |
| Durable server | `check_durable_server.py` |
| PostgreSQL server runner | `check_postgres_server.py`, with Airlock cloned beside Loom |

The server runner needs the `AIRLOCK_TOKEN` repository secret, a token with read
access to `absmach/airlock`. Without it the job warns and runs nothing. Runner
evidence directories are uploaded as artifacts when a job fails. Toolchain versions
(OTP 29, Elixir 1.20.4, rebar3 3.27.0) are set at the top of the workflow.

## Python worker SDK

```sh
python3 scripts/check_python_worker.py
```

Starts a disposable in-memory Loom host (`packages/loom_server/scripts/python_worker_host.exs`,
`MIX_ENV=test`) and runs the SDK's unit and integration tests against it, including the
kill-a-worker-after-three-calls demo (about 30 seconds, one lease), then the
JavaScript SDK's unit and integration tests (one `test/*.test.js` file at a time, with its
own kill demo) when Node 18+ is installed, and the Go SDK's when Go is. The AI adapter
tests run when their libraries are given: `LOOM_AI_SDK_DIR` (an npm prefix with `ai` 7
and `@ai-sdk/mcp`) and `LOOM_OPENAI_AGENTS_DIR` (a `pip install --target` directory with
`openai-agents` and `cryptography`); `scripts/release/prepare.py` installs both. With
`--require-adapters`, as in CI and releases, a missing library, Node or Go fails the run
instead of skipping its tests. Needs Python 3.9+ and the server's Mix dependencies. Unit tests alone need no host:
`python3 -m unittest discover -s packages/loom_python/tests -p "test_unit.py"` and
`npm test` in `packages/loom_js`.

## Airlock and execution accounting

For adapter or policy-callback changes, use a compatible Airlock checkout (set
`LOOM_AIRLOCK_PATH` if it is not the sibling checkout), then run:

```sh
(cd packages/loom_airlock && mix test test/integration_test.exs)
(cd packages/loom_server && mix test test/fleet_test.exs)
```

Airlock tests use deterministic processes and a loopback provider, including the
actual gateway HTTP path. They cover cleanup and accounting acknowledgement recovery,
make no paid provider calls and do not qualify sandbox isolation. Fleet tests cover
call bounds, concurrent reservations, replay, overruns and authorization. PostgreSQL
cases require the configured disposable server fixture; default local execution is
not persistence proof. Use the server PostgreSQL runner below for storage changes.

Consumers must separately test their credit holds, commercial policy, payment events,
product database, tenant boundaries and coordinated restore. The
[accounting reference](execution-accounting.md#source-and-verification-map) maps
these boundaries to their implementation and tests.

## Select a PostgreSQL integration runner

Run these from the repository root with a **new output directory**. They own their
disposable databases and cleanup, preserve logs/reports, and do not use the selected
persistent preview. Most functional runners require Docker Compose, OpenSSL,
Python 3, rebar3 and Elixir/Mix. Fetch relevant dependencies first.

| Changed boundary | Command |
| --- | --- |
| Application HTTP/client APIs, evidence and instance restart | `python3 scripts/check_postgres_server.py --output /tmp/loom-server-check` |
| The folder server (`loom_service`), its tokens and crash recovery with Python workers | `python3 scripts/check_durable_server.py --output /tmp/loom-durable-check`; `--image NAME` tests a built Docker image, `--browser` also the dashboard in a browser |
| The Compose stack | `python3 scripts/compose.py up`, then `python3 scripts/check_compose.py --restart` and `node scripts/check_compose_browser.cjs`; started with `--workflows scripts/fixtures/durable_server/workflows`, the first one checks a mounted folder instead |
| Config, TLS, codec, core migrations | `python3 scripts/check_postgres_foundation.py --output /tmp/loom-foundation-check` |
| Store CRUD, transactions, indexes, ownership | `python3 scripts/check_postgres_store.py --output /tmp/loom-store-check` |
| Native workflow semantics, recovery, SDK parity | `python3 scripts/check_postgres_engine.py --output /tmp/loom-engine-check` |
| Host SQL effects and receipts | `python3 scripts/check_postgres_effects.py --output /tmp/loom-effects-check` |
| Outbox claims, dispatch and fences | `python3 scripts/check_postgres_outbox.py --output /tmp/loom-outbox-check` |
| Sender/receiver integration | `python3 scripts/check_remote_host.py --output /tmp/loom-remote-check` |
| Coding PostgreSQL recovery and packaged product | `python3 scripts/check_postgres_code.py --output /tmp/loom-code-check` |
| Embedded instance lifecycle and package consumers | `python3 scripts/check_postgres_embedded.py --output /tmp/loom-embedded-check` |
| Dashboard host, actions, recovery, browser and package integration | `python3 scripts/check_postgres_dashboard.py --output /tmp/loom-dashboard-check` |

Several runners include lower-layer checks. Do not run foundation, store and engine
back-to-back merely because all three exist. Native shared build outputs and Mix
host builds mean broad runners should execute sequentially in one checkout.

For browser runners install package Node dependencies and matching Playwright
Chromium, or set `CHROMIUM_PATH` to an installed compatible executable:

```sh
(cd packages/loom_dashboard && npm ci && npx playwright install chromium)
CHROMIUM_PATH=/path/to/chrome \
python3 scripts/check_postgres_dashboard.py --output /tmp/loom-dashboard-check
```

The gate runs the existing dashboard journeys plus `check_dashboard_timeline.cjs`.
On an already migrated **disposable** dashboard fixture with its PostgreSQL test
environment configured, `python3 scripts/dashboard_postgres_browser.py /tmp/timing-check --timeline-only`
starts a seeded host and runs only the timeline journeys. Create the output
directory first. The timeline runner checks graph preservation, exact-attempt
navigation, recorded approval boundaries, gate selection, zoom, reload/reconnect
and mobile focus without submitting operations.
`examples/dashboard_host/test/execution_timeline_test.exs` separately exercises
retained-history paging beyond five attempts, stale membership, exact selection
and reload. Its synthetic retained-record fixture runs only in the disposable
host test database; it does not seed the persistent preview. Native paging is
covered by `loom_attempt_history_tests` on ETS and the PostgreSQL native runner.
`loom_approval_timing_tests` checks atomic rollback, event pruning, bounded repeated
waits, legacy coverage and clock anomalies. SDK and host fixtures exercise actual
approval, rejection and cancellation; command replay must preserve boundaries.
`loom_dependency_timing_tests` adds root exclusion, independent step timing metadata,
legacy attempt-only cursors across wait reentry, retained occurrence IDs,
explicit admission links, aggregate retention bounds, rollback and legacy upgrade. SDK tests
exercise actual dependency release, cancellation and recovery; host/browser
fixtures check grouped timing rows, exact wait/attempt selection,
expansion controls and polling persistence, partial-page disclosure,
reload and mobile focus.

The browser command above is a substantial host gate, not a quick CSS check. For
manual inspection use the [native preview](development.md#native-dashboard-preview).
Never point a destructive qualification script at that preview or a product database.

For shell and styling changes, use the read-only responsive browser check against
a running preview. It covers sidebar persistence, mobile navigation, keyboard focus,
main-page overflow and restricted preference storage, and saves screenshots:

```sh
LOOM_DASHBOARD_URL=http://127.0.0.1:4116 \
CHROMIUM_PATH=/path/to/chrome node scripts/check_dashboard_shell.cjs
CHROMIUM_PATH=/path/to/chrome node scripts/check_dashboard_storage.cjs
```

Omit `CHROMIUM_PATH` when the matching Playwright browser is installed. Set
`LOOM_SCREENSHOTS` to change the default `/tmp/loom-dashboard-shell` output directory.

The Settings section has a separate read-only browser check. It verifies section
navigation and browser-local theme/sidebar preferences without changing server data:

```sh
LOOM_DASHBOARD_URL=http://127.0.0.1:4116 \
CHROMIUM_PATH=/path/to/chrome node scripts/check_dashboard_settings.cjs
```

The [built-in handbook](../user/README.md#verify) has focused route tests and a
read-only `check_user_guide.cjs` browser check for help links, search, deep links,
mobile reading, printing and the no-JavaScript fallback.

The documentation checker validates repository-relative links and Markdown heading
anchors across active guides and the archive. It does not fetch external URLs.
Original Synth brief links are upstream repository references, preserved verbatim
and reported separately from Loom links.

## Small end-to-end smoke

When a compact overall sanity check is warranted, the existing persistent probe
covers execution, scoped dashboard reads, restart and logical restore:

```sh
CHROMIUM_PATH=/path/to/chrome \
python3 scripts/check_postgres_load.py --output /tmp/loom-smoke \
  --probe --runs 20 --viewers 1 --seconds 20
```

It adds 80 produced workflows to 20 primary seeds plus small control/scope fixtures,
then verifies retained data and cleans up. The PG-6 closure run took about 55 seconds;
your setup may differ. Use a ten-minute run budget plus cleanup for this small
profile. Stop and investigate a specific failure or stall rather than silently
expanding the profile or relaxing a threshold.

The report deliberately retains `qualification: false`: this probe does not certify
1k/10k/100k workloads or hour-long stability. PG-6 was closed under a separately
recorded reduced scope; see [the evidence](../archive/pg6-release-qualification.md).

## Broad checks, only when explicitly needed

| Purpose | Runner |
| --- | --- |
| Full current functional release/consumer matrix | `check_postgres_release.py` |
| Persistent physical/logical restore, PITR and operating failure drills | `check_postgres_operations.py` |
| Comprehensive removal/import/functional/operating matrix with bounded probe | `check_pg8_release.py` |
| Original all-gate retained-history and one-hour soak campaign | `check_postgres_qualification.py` |

All take `--output /tmp/a-new-evidence-directory`; browser-dependent runs may need
`CHROMIUM_PATH`. These are separate release/performance tasks, not the default
acceptance for documentation, one adapter or a small feature. The historical
`check_d3_release.py` entry point delegates to the current PostgreSQL functional
runner. Do not read old Mnesia fixture commands as current runtime instructions.

## Offline legacy migration

Use the frozen corpus when changing target import behavior. Relevant commands are
`check_postgres_projection.py`, `check_postgres_semantics.py`,
`check_postgres_migration.py` and `check_frozen_legacy_import.py`, each with a fresh
`--output` directory. Select the affected boundary instead of rerunning all of them.
The frozen-import check proves the target path works with Mnesia unavailable.

Legacy backend/live-import/source-restore tests run only through
`python3 scripts/check_pinned_legacy.py --output /tmp/loom-legacy-check`. It compiles
an isolated old revision. Removed Mnesia modules and their old direct EUnit commands
are not part of the current runtime. Keep the pinned corpus and seals immutable.

## Reading reports and handling failures

A useful pass requires a successful process exit, a passing root/required child
report and successful owned-resource cleanup. Check the reported revision and source
fingerprint: a run that rejected mid-run source changes is not a same-candidate pass,
even if individual scenarios passed. Interrupted and failed reports remain evidence
of those attempts; do not rename or edit them into passing results.

Read the failed stage's retained log, fix the concrete problem and repeat the
smallest relevant check. Timeout budgets, byte limits, authorization or retained-data
assertions must not be weakened merely to produce a green run. Record uncertainty
or untested profiles honestly. Live provider tests are opt-in and consume account
quota; deterministic checks remain the default.

## Historical standalone acceptance

<a id="mcp-acceptance"></a>
<a id="provider-and-phi-diagnostics"></a>
<a id="worker-to-planner-clarification-acceptance"></a>
<a id="phase-3-feedback-acceptance"></a>

Older validation/design records reference the former standalone MCP, planner
clarification, provider/Phi diagnostics and dynamic feedback acceptance scenarios.
Their original commands and implementation are retained in Git history; those
modules are not shipped in the current embedded workspace. Use current SDK,
operation and coding-agent tests for supported behavior. Historical live results
remain dated evidence, not an instruction to run providers or a present-day claim
that the removed interfaces exist.


## Resource and capacity qualification

Run `mix test test/resources_test.exs` in `packages/loom_elixir` on ETS and the
existing disposable SDK PostgreSQL fixture. Run the dashboard host resource,
capacity, outstanding-capacity, budget, Runs-view and navigation tests against the
owned PostgreSQL host fixture. `python3 scripts/dashboard_postgres_browser.py
OUTPUT --resources-only` adds the resource browser journeys. It requires the same
disposable, migrated PostgreSQL environment as the other browser runners; it
installs synthetic sandbox observations only in that process. Always use a fresh
browser database so recovery of a previously interrupted fixture does not change
its expected approval state. Never run this seeding fixture against user previews.
