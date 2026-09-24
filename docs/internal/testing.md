# Testing

Deterministic checks require no paid agents. Validation records belong in
[validation history](validation.md).

## Current complete PG-8 qualification

```sh
CHROMIUM_PATH=/path/to/chrome python3 scripts/check_pg8_release.py --output /tmp/loom-pg8-check
```

This runs the functional release matrix, sealed migration/corruption tests, offline
import with Mnesia unavailable, persistent PostgreSQL backup/PITR and failure drills,
runtime defaults, isolated pinned legacy-source tests, and a bounded workload probe.
It requires Docker, the Erlang/Elixir toolchain and Chromium. It neither changes the
selected preview nor qualifies PG-6's deferred large tiers and one-hour soaks.
Current releases contain no Mnesia application or legacy store/effects/outbox modules.

The scenario catalogue below includes historical qualification records. Mnesia-only
schema/live-import/source-restore scenarios now run **only** through
`python3 scripts/check_pinned_legacy.py --output /tmp/loom-legacy-check`, which archives
revision `75e30560f143f8fb9947a4a4ea5e4ba64604200f` into an isolated checkout.
Current engine restart/restore scenarios use `check_postgres_engine.py`; current
host recurring and effect recovery scenarios use `check_postgres_dashboard.py`.
ETS microbenchmarks are explicitly ephemeral; durable D4 entry points now provision
PostgreSQL. Do not use historical direct Mnesia commands against current packages.

## PostgreSQL functional release qualification (PG-6.1)

```sh
CHROMIUM_PATH=/path/to/chrome \
python3 scripts/check_postgres_release.py --output /tmp/loom-pg6-release-check
```

Use a new output directory and an installed Chromium, or omit `CHROMIUM_PATH` when
Playwright's matching browser is available. This runs seven PostgreSQL gates on
one unchanged source fingerprint: engine/SDK, effects, outbox, remote host, coding,
embedded packages and dashboard. It also checks architecture, formatting, fresh
native build/xref and dashboard components. Each child owns disposable databases
and must report successful cleanup. No preview data or paid providers are used.

For the coding subset, run:

```sh
python3 scripts/check_postgres_code.py --output /tmp/loom-pg6-code-check
```

It provisions SQL databases for the full coding suite, killed-VM recovery, fresh
inspection consumer and two-VM packaged release replay. The dashboard gate now
includes a fresh pinned-Git consumer serving its SQL release and packaged assets
with Mnesia stopped. These functional fixtures use tmpfs; backup/PITR,
persistent-media failures and workload tiers remain separate PG-6 checkpoints.
See [PG-6 qualification](pg6-release-qualification.md).

## Combined D3–D5 release qualification

Run `python3 scripts/check_d3_release.py` for the combined supported-profile matrix.
It checks one source fingerprint across native/SDK/product/dashboard/host suites,
formatting, fresh xref, multi-VM recovery/restore/retry/repair/remote scenarios,
isolated package consumers, release builds and Chromium. It retains a JSON report,
logs and screenshots under a new `/tmp/loom-d3-release-*` directory, uses disposable
databases and an ephemeral HTTP port, and does not invoke providers or change Git.
See [D3 qualification](d3-qualification.md) for the completion gates, host compatibility
obligations, restore assumptions and explicitly deferred profiles. Hex dependencies
may require cache/network; browser checks require the local Playwright installation.
The historical D3 runner now includes the D5 bulk/control VM fixtures and recurring
schedule/browser stage: 27 stages in the [D5 closure record](d5-qualification.md).
Use `--output /tmp/loom-d5-release-check` with a new directory to retain a fresh report.

## D4 concurrent dashboard qualification

After building dashboard assets, run from the repository root:

```sh
CHROMIUM_PATH=/path/to/chrome \
python3 scripts/check_dashboard_load.py --output /tmp/loom-d4-load
```

Use a new output directory. The default matrix combines 100/1,000 retained primary
runs, 0/1/8 Chromium viewers, four SDK readers and 80 new local workflows offered at
four per second. It checks scoped counts, gate transitions, completion, query/render
and interaction latency, memory/storage growth and viewer cleanup. Each profile
uses fresh disposable Mnesia and an ephemeral loopback port. It invokes no model
providers. Run this separately from other test/build loads, then run the release
matrix against the same source fingerprint. See
[load qualification](design/dashboard-load-qualification.md) for fixed gates,
measurement definitions, reproduction details and excluded workloads.

## Generic engine

D5 bulk fixtures in `loom_protocol_tests` and `loom_workflow_tests` cover frozen
target bounds, mixed outcomes, scope/actor authority, duplicate callers, revoked
permissions and explicit continuation. Three disposable VMs reopen and restore a
batch interrupted between a committed cancellation and recording its item receipt;
replay recovers that receipt without repeating the workflow transition. The SDK
suite covers the builder and public command/result APIs. Dashboard/host bulk tests
cover opt-in, cross-page bounds, frozen selection, current authority, asynchronous
dispatch, pending reconnect/continuation and withheld receipts. The browser suite
checks keyboard/mobile preview, confirmation and passive receipt reload. Bulk retry
fixtures add exact-attempt eligibility/schedule checks, operation identity, stored
version compatibility and a three-VM retry receipt-gap reopen/restore scenario.
The SDK suite verifies retained attempts/deadlines. Host tests qualify verified-only
retry selection, scheduled-attempt exclusion, exact preview across filters, mode
switching, stale partial rejection, permission/read revocation and worker authority.
Pending retry bookmarks remain passive until explicit continuation, preserving
original attempts and withholding revoked outcomes. Chromium covers two verified
retry selections, desktop/mobile preview, keyboard confirmation and typed receipt
reconnect/reload. See [bulk retries](design/bulk-retry.md) and
[bulk cancellation](design/bulk-cancellation.md).

From the repository root:

```sh
python3 scripts/check_architecture.py
python3 scripts/check_postgres_engine.py --output /tmp/loom-engine-check
rebar3 xref
```

The root Rebar workspace contains only `loom_store` and `loom_core`. The boundary
check rejects coding dependencies in the engine, Erlang compatibility modules in
Loom Code, direct native-internal calls from the Elixir product, and private
product workflow storage/lifecycle implementations.

Tests cover protocol validation, workflow/gate commands, idempotency, scope,
authorization, capacity, Mnesia recovery and legacy generic record reading. Effect
fixtures additionally verify persisted intent envelopes, authenticated completion,
invalid results, revoked authority and uncertain cancellation for all effect classes.
Store tests race conditional commits, inject failures after staged writes, migrate
unversioned scoped records with a backup, reject future schemas, and preserve counter
ordering. Three disposable Erlang VMs verify an acknowledged commit and an interrupted
transaction across abrupt `halt` calls without orderly Mnesia shutdown. Workflow tests
also race approvals and exercise parallel operation admission on both ETS and Mnesia.

`rebar3 eunit --module=loom_import_tests` qualifies offline generic standalone import:
source/destination identity, supported layouts, scoped reads, budgets and legacy costs,
command receipts, backup failures, transaction rollback, concurrent imports, bounds
and counter floors. Four disposable VMs verify abrupt exit, idempotent reopen and
fresh restoration of pre/post-import backups, including host evidence and no
accidental operation invocation. See [standalone import](design/standalone-import.md).

`loom_workflow_tests` also qualifies accounting corrections: original settlements,
effective charges and unknown reservations, exact receipt authorization, replay and
revocation, concurrent updates on ETS/Mnesia, schema/history bounds, unchanged gate
evidence and subsequent reconciliation. Three fresh VMs recover one audited adjustment
and its receipt across abrupt exits without dispatch or budget replenishment. SDK
tests exercise the same command and builder. See the
[accounting contract](design/operation-budgets.md#authorized-accounting-corrections).

Event-retention fixtures in `loom_workflow_tests` cover per-workflow versioned windows,
ordered cursor pages, authorization before exposing bounds, concurrent pruning/reads,
rollback of staged pruning, retained approval audit and command replay. Three fresh
VMs preserve floors, pinned limits, accounting corrections and unknown reservations
through abrupt restart and a quiescent full backup restored into a fresh directory.
SDK tests pause a subscription page until its cursor expires,
then explicitly reconnect from a fresh snapshot. The dashboard scenario is:

```sh
cd examples/dashboard_host
LOOM_EVENT_HISTORY_LIMIT=2 mix test --only retention
```

It checks expiry/ahead notices, subscription recovery, approval controls and reconnect
with a disposable database. See [event history](design/event-history.md) for the
separate lifetime of event windows, command receipts/audits and diagnostic records.

Outcome inspection tests cover scope/attempt bindings, command replay/conflicts,
adapter compatibility, correlated generations, forged/missing receipts, output
bounds, current authority, duplicate job results, eight-job capacity and the
32-check attempt limit. Timeout/restart tests verify that inspection is stopped,
interrupted requests are not replayed, and confirmed evidence survives a fresh
instance. No inspection resumes work. The host/Chromium scenario recovers a lost
fixture response through **Check outcome**, including keyboard confirmation and
mobile/reconnect views. See the [inspection contract](design/effect-reconciliation.md).

External cancellation tests additionally cover strict scope/revision/attempt bindings,
separate action/result authority, command replay versus inspection ID conflicts,
invalid/forged/missing receipts, unresolved outcomes and legacy capability rejection.
Timeout and Mnesia restart preserve the request without re-sending it; later inspection
settles evidence without resuming. Host tests race completion and cancellation in the
fixture effect boundary and verify late completion cannot overwrite cancellation.
LiveView/Chromium verify exact-attempt confirmation, revoked permissions, keyboard,
mobile and reloaded cancellation evidence. These fixtures use no paid providers and
do not qualify a durable remote executor or production cleanup mechanism.

The optional `Loom.Effects` host Mnesia helper adds atomic mutation/receipt and
cancellation-fence tests, twenty completion/cancellation races, concurrent capacity
admission, exact intent/input bindings, callback/output/deadline rollback, nested
transaction rejection and schema/layout compatibility. Three disposable Erlang VMs
halt after acknowledged writes and during another mutation, then verify no partial
host row or resurrected effect. SDK/host tests reopen the public ledger and restart
the host receipt service. `python3 scripts/check_host_effect_recovery.py` runs two
separate dashboard host VMs and recovers a lost draft response after abrupt exit
through the authorized public SDK, leaving the workflow suspended with one attempt.
See the [host effect contract](design/host-effect-boundary.md).

`rebar3 eunit --module=loom_effects_mnesia_tests,loom_effects_remote_tests` additionally
qualifies `fence/2` before acceptance and after deadline, bounded fence admission,
lost requests/completion/cancellation acknowledgements, concurrent duplicate delivery,
twenty delivery/fence races and late execution. The remote fixture uses ephemeral
loopback TCP sockets and separate sender/receiver VMs. A receiver worker survives
abrupt sender exit; receiver restart preserves receipts/tombstones and leaves lost
pending workers unresolved. These tests require permission to bind loopback sockets;
the sandbox's `eperm` is not a product failure. SDK tests reopen pre-acceptance fences.
See the [receiver contract and qualification limits](design/remote-effect-boundary.md).

Remote submission tests exercise optional `submit/2`, pinned dispatch compatibility,
separate submit/result authority, callback timeout, malformed/forged receipts,
identity/reference mismatches, private projection, replay and Mnesia restart without
resubmission. Cancelling a blocked remote read-only submission preserves uncertainty.
Host tests cover asynchronous completion, lost acknowledgements and durable admission
receipt verification after completion. The host two-VM qualification covers three
profiles (local lost response, acknowledged remote work, lost remote acknowledgement),
and Chromium checks the remote evidence panel, keyboard inspection, reload and mobile.
The fixture uses a host-owned task; real network delivery and remote fences remain
host responsibilities. See [remote submission](design/remote-submission.md).

`rebar3 eunit --module=loom_outbox_mnesia_tests,loom_outbox_remote_tests` qualifies the
opt-in durable sender helper: immutable identities/destinations, scoped reads,
bounded capacity and claims, backoff/deadlines, current/revoked/cleanup authority,
receipt verification, callback/dispatcher death and cancellation racing with delivery.
Four sender VM boots use a separate receiver VM over ephemeral loopback sockets:
queue/fence intent survives abrupt exit, remote completion survives sender death
before receipt recording, and recovery produces one receiver mutation while retaining
attempt counts. SDK tests reopen the public facade. The
[outbox contract](design/durable-outbox.md) distinguishes sender snapshots from
receiver evidence and documents host-owned transport/supervision.

`python3 scripts/check_remote_host.py --output /tmp/loom-remote-postgres-check`
provisions disposable PostgreSQL databases and exercises the public SDK submit/inspect/cancel
adapter integration with a pinned receiver identity and authenticated loopback frames.
It verifies queue admission is not remote evidence, native inspection never dispatches,
current/revoked authority at both peers and in native result policy, forged/stale
evidence rejection, cancellation ordering, and capacity/usage settlement without
automatic workflow continuation. It also tests receiver pool loss, changed ledger
identity and atomic document/receipt rollback. The runner uses five
sender and two receiver VM boots with separate PostgreSQL databases, an injected lost reply,
abrupt receiver shutdown and a real supervised dispatcher, with Mnesia stopped.
Direct `mix test` requires the runner's provisioned fixture. See the
[PG-4 evidence](pg4-remote-host.md). The
[example contract](../../examples/remote_host/README.md) states the protocol bounds
and excludes Internet transport/encryption and arbitrary external executor cleanup.

Continuation regressions now cover a fully reconciled final step in ETS and Mnesia:
explicit resume settles the workflow without waiting for another task notification,
creating another attempt or repeating the operation.

## Loom Code

```sh
cd packages/loom_code
mix test
mix format --check-formatted mix.exs 'lib/**/*.ex' 'test/**/*.exs'
MIX_ENV=prod mix release
```

Requires Git, Linux, a C compiler and Python 3 for process fixtures. Tests create
real disposable repositories and use deterministic Elixir agents. They exercise
repair, bounded failure, reviewer tampering, exact-candidate approval, idempotency,
branch publication, direct-SDK gate bypass attempts and cancellation. Runtime tests
verify output/time bounds and cleanup of detached children on owner death.
A separate BEAM process is killed with SIGKILL after a mutation begins; recovery
must preserve the acknowledged attempt, suspend it and never invoke it again.
This verifies local log recovery, not power-loss/cluster-failover guarantees.

The legacy Erlang coding tests and CLI/TUI/MCP acceptance scripts were retired
with that implementation. Historical live-agent findings in `validation.md` are
not evidence for the replacement. Live provider qualification requires an
explicitly selected/configured agent and remains separate from these tests.
The [D2 matrix](d2-qualification.md) records renewed Codex CLI qualification and
offline fixtures for all five provider streams. To rerun the explicitly opted-in
ChatGPT-account CLI scenario (three turns, no direct LLM API calls):

```sh
cd packages/loom_code
mix run scripts/qualify_d2_cli.exs --codex-chatgpt
```

It refuses API-key login and removes API-key environment variables in its own
process. Existing account quota applies. Other providers are not exercised live.
The script retains a disposable repository and sanitized qualification report,
stops at the approval gate and verifies the original branch did not change.

## SDK and dashboard

```sh
cd packages/loom_elixir
mix test
mix format --check-formatted
```

```sh
cd packages/loom_dashboard
mix test
cd ../../examples/dashboard_host
mix test
```

SDK tests cover native commands/builders, named/via supervision, event cursors,
acknowledgment/reconnect, revocation and instance lifecycle. Dashboard host tests
cover scoped LiveView access, filters, workflow/attempt/evidence rendering,
escaping, reconnect and compiled static assets. Operator-action coverage includes
approve/reject/cancel, exact reviewed revision/evidence, read-only hosts, revoked
permissions, native-policy denial, forged browser fields, receipt failures and
stale confirmations. Package tests verify failure handling and preservation of
prepared commands for retries after an ambiguous response. Native tests check
decision audit fields and one decision event on replay.

Attempt evidence checks cover exact workflow/step binding, revoked reads, bounded
input/output omission, UTF-8 log tails, missing historical evidence and Mnesia
recovery of persisted input. Dashboard checks exercise literal log search,
HTML escaping, missing versus null values, bookmark/reconnect and evidence removal
after revocation. Activity tests additionally exercise a real deterministic Python
process, pause/catch-up, level filtering and remount. Native tests check owner-bound
append callbacks, revoked writers/readers, redaction failures, retained sequence gaps,
the 1024-record capture ceiling, payload bounds and Mnesia reopen. SDK tests verify
one unacknowledged activity page, cursor reconnect, invalid acknowledgments,
subscriber death, bounded line framing and withheld overlong/invalid UTF-8 lines.
Loom Code checks pre-completion process output and exclusion of private provider
reasoning/raw tool content, split/large structured records, provider completion
markers, final-response selection, permission denials and sanitized process errors.
None of the automated suites require paid agents.

From the repository root, isolated consumer/release checks use temporary local
Git snapshots; they never commit to the working repository:

```sh
python3 scripts/check_embedded_package.py
python3 scripts/check_postgres_embedded.py --output /tmp/loom-embedded-postgres-check
python3 scripts/check_dashboard_package.py
```

The SDK check builds path and pinned-Git consumers with the C compiler disabled,
removes the original source checkout and boots a Mnesia release twice. The dashboard
check builds a pinned-Git consumer, removes asset sources and serves compiled assets
from its release. Hex cache/network is required for dashboard dependencies. Both
checks verify that generic releases exclude Loom Code.

Artifact checks cover bounded/escaped catalogs, unsafe link rejection, callback
failures, identity binding, native and artifact-permission revocation on saved URLs,
download headers and reconnect. The demo report uses only available bounded output;
these checks do not qualify a production artifact store.

For browser UI changes, also use `scripts/check_dashboard_browser.cjs` against the
running fixture host described in [its guide](../../examples/dashboard_host/README.md).
It checks approval, rejection and cancellation with a reason, confirmation keyboard
focus, mobile overflow, filters, graph interaction, reconnect and remount. It also
exercises keyboard attempt selection, evidence/search bookmarks, actual process
activity, redaction, pause/resume, loss/duplicate-free reconnect within retention,
level filters, structured model/tool summaries, individual token reports without
duplicates, keyboard artifact downloads and mobile evidence layout. The token
fixture is explicitly synthetic and uses no LLM. Component/parser tests cover
unknown/zero/malformed usage, failed CLI exits and withheld metadata; the independent
Code consumer routes a local CLI report through native activity and the same renderer.
The host must have Python 3, its default
deterministic fixtures and action callbacks
enabled.

Retained measurement tests additionally cover one absolute report per attempt,
idempotency across reordered counters, conflicts, unknown and zero coverage, generic
units, all retained attempts beyond snapshot limits, exact integer overflow, revoked
authority and both storage backends. CLI fixtures report before exit even when activity
capture is unavailable. The five-VM restore check preserves an exact token report and
its workflow total; the Code consumer keeps custom-agent usage explicitly unknown.
The browser checks retained reports and keyboard disclosure of Workflow token usage.
Evaluation provenance checks cover schema bounds, escaping, legacy Unknown, original
validation attempt/tree across repair and candidate handoff, native/product revocation,
and passive inspection. Full backup/restore and abrupt reopen preserve the exact
stored evaluator metadata; browser checks exercise keyboard disclosure persistence
and mobile layout for the shared non-coding renderer.
Claude CLI fixtures additionally cover multi-model totals, cache normalization,
per-dimension completeness, zero/overflow, crash/duplicate results and early reports
before failed exits. The independent Code consumer runs both Codex and Claude
fixtures through native measurement storage; browser checks cover cache-write
rendering and keyboard scrolling inside mobile token tables. No live provider is used.

Outstanding-capacity tests race eight admissions on both stores, retain uncertain
reservations through restart and revoked inspection, count legacy attempts, release
undispatched queues, isolate instances and prevent duplicate release. The two-VM host
recovery qualification also configures a finite ceiling, proves it remains full after
abrupt exit, and admits fresh work only after verified recovery. SDK, LiveView and
browser checks expose held/released/denied capacity without retry/resume controls.

A task-dispatch regression holds the store transaction lock and asserts that no
start-running acknowledgement arrives before the intent can commit. This catches
reply-before-state-entry ordering that could otherwise let fast completion overwrite
a still-uncommitted intent. Synchronous transitions persist before replying.

Budget checks add competing integer reservations on both stores, cumulative workflow
limits, verified zero/overrun charges, unknown and malformed usage, separately revoked
settlement authority, legacy-history denial, replay and interrupted terminal usage
inspection. The host recovery script now runs three VMs/two abrupt exits and verifies
both pending reservations and settled charges. Enable budget host tests with
`LOOM_BUDGET_MICROUNITS=1000000 mix test`; default tests preserve disabled compatibility.
Browser budget coverage uses `LOOM_CHECK_BUDGET=1` with a fresh budget-enabled host.

The D3 continuation checkpoint extends `check_host_effect_recovery.py` to four VMs
and three abrupt exits. After budget recovery it explicitly resumes verified work,
then proves outputs/charges/attempt counts survive interruption and receipt replay
starts nothing. The dashboard browser script also confirms continuation with keyboard
and mobile checks and reopens the preserved draft before proceeding to cancellation.

For the D3 backup/restore checkpoint, run `python3 scripts/check_host_restore.py`.
Five disposable VMs back up a quiescent full database, restore it into a fresh
directory, reopen after an abrupt exit, and reject corrupt/missing-receipt artifacts.
The launcher disables seeding and HTTP serving and makes no provider calls. It owns
all temporary databases and accepts no production restore target. Native EUnit also
restores version-zero/future-version artifacts to verify migration, counters, scope
isolation and fail-closed schema handling. See [the restore boundary](design/backup-restore.md).

For explicit retry, run `python3 scripts/check_host_retry.py`. Three disposable VMs
qualify the original host fence, retry-safe receipt, separate attempt/usage records,
receipt replay and original deadline across two abrupt exits. Native tests also crash
between request commit and activation and revoke retry authority before invocation.
The dashboard browser script now covers retry confirmation and both retained attempts
on keyboard, mobile and reload. No provider calls are required.


For delayed retry, run `python3 scripts/check_host_scheduled_retry.py`. Three VMs
qualify one pending schedule across restart and the consumed schedule across a second
abrupt exit, with separate charges and the original host fence/deadline. Native tests
exercise timing, cancellation, command races/replay, fresh due/invocation authority,
changed evidence, expiry, schedule-count bounds, budget denial, restart and interrupted
activation. Host and browser checks confirm schedules and cancellation with exact
server-bound targets/times, reload, keyboard access and mobile layout. See the
[delayed retry contract](design/delayed-retry.md).


For bounded fixed-DAG repairs, run `python3 scripts/check_host_repair.py`. Three VMs
preserve an admitted repair and its charge, inspect an interrupted source, then stop
a repeated candidate after explicit continuation. Native ETS/Mnesia tests also cover
unchanged progress/cycles, policy limits, missing/forged evidence, authorization and
evidence/deadline races, technical retry accounting, budget denial and satisfied-output
passthrough without invocation. Loom Code tests prove repeated trees stop another
agent call and direct submissions cannot strip guards. The browser checks source links,
fingerprints, disclosure persistence, keyboard/mobile rendering and reload. These
fixtures invoke no paid agent or LLM API. See [repair progress](design/repair-progress.md).

## D4 cohort baseline

From `packages/loom_dashboard`, run
`MIX_ENV=test mix run ../../scripts/check_dashboard_cohort.exs` for disposable
ETS/Mnesia metadata fixtures at 100, 1,000 and 5,000 rows. It checks authorized
aggregate totals, measures 20 warm query/list/component-render samples per size,
and reports resident table memory plus Mnesia directory bytes. It does not execute
operations or call providers. See the [measurement contract and limits](design/workflow-aggregates.md).
Native and dashboard-host suites cover cohort boundaries, filtering, pagination,
revocation, unknown durations and snapshot consistency; the browser script checks
bookmarked UTC controls and mobile table containment.

The indexed variant adds newest-first bound-cursor checks, a narrow creation window
and early refusal timings. `loom_store_generic_tests` verifies transactional index
moves/deletes/rollback, schema-1 backup migration and restore, and missing schema-2
readiness rejection. The existing abrupt-VM fixture now also checks that committed
index keys survive and uncommitted moves disappear. The full release runner remains
applicable to these D4 storage changes; use it to requalify recovery, imports,
backup/restore, consumer packaging and browser behavior on one candidate.

## D4 execution observations

The cohort benchmark `scripts/check_dashboard_cohort.exs` now also records list and
narrow aggregate costs with `include_execution: true`, operation-panel rendering,
response/HTML sizes and the optional projection's limit status. Run from
`packages/loom_dashboard` with `MIX_ENV=test mix run ../../scripts/check_dashboard_cohort.exs`.
Synthetic records intentionally have no worker execution or persisted step states;
unknown step counts are expected, and this is not a concurrency/worker-load benchmark.
The 5,000-record sample exceeds the 10,000-readable-step projection budget while
retaining valid run totals. Native real-queue and timeout/restart tests, host
revocation/reconnect tests and the browser's scoped mobile table checks cover the
[execution contract](design/execution-observability.md) separately. The combined
release runner remains usable for these D4 changes.

## D4 durable reservation observations

From `packages/loom_dashboard`, run
`MIX_ENV=test mix run ../../scripts/check_dashboard_reservations.exs` for bounded
reservation counts and render/query measurements at 100/1,000/5,000 synthetic
workflows with three attempt records each. It covers full/narrow cohorts and
explicit refusal rather than partial totals, with scope/read denials and no
provider/worker calls. This is distinct from active-worker/concurrent-viewer scale
qualification. Native tests add actual schema-2 backup restoration, abrupt index
rollback/recovery, concurrent settlement, legacy uncertainty, import readiness and
zero-local-worker/held-reservation scenarios. The combined release runner includes
these tests and current packaging, restore and browser checks.

## D4 finish-time observations

From `packages/loom_dashboard`:

```sh
MIX_ENV=test mix run ../../scripts/check_dashboard_history.exs
```

Disposable ETS/Mnesia fixtures compare 100/1,000/5,000 retained workflows whose
creation dates precede the finish interval. Twenty measured reads/renders check
full/narrow buckets, foreign/denied records, missing timestamps and bounded refusal.
No providers or preview servers are used. Native tests additionally cover percentiles,
range edges, concurrent snapshots, transactional key moves, schema-3 full restoration,
missing readiness and crash durability. SDK/host/browser tests cover real lifecycle
transitions, revocation, refresh/reconnect, keyboard disclosures and mobile overflow.
The combined release runner now qualifies schema-5 packaging and recovery while
retaining the schema-4 finish-index readiness requirement.

## D4 executor inventory

From `packages/loom_dashboard`:

```sh
MIX_ENV=test mix run ../../scripts/check_dashboard_executors.exs
```

This disposable cached-provider benchmark measures 1/32/128 reported executors with
foreign/denied and stale rows. It measures 20 warm reads/renders without network
probes. Native tests cover strict row/size/version bounds, scope and authority,
revocation during the callback, current versus last-reported health, callback failure,
timeout and caller-exit cleanup. SDK/dashboard/host tests cover independent permissions,
workflow-filter independence, missing-data states, refresh/reconnect and revocation.
Remote-host tests authenticate a separate health request, reject wrong pins/keys and
scope, preserve pending outbox state, and clear health after receiver loss. The
multi-VM remote fixture observes the same receiver identity across restart. The
combined release runner includes these tests and mobile Chromium checks.

## D4 usage aggregation

From `packages/loom_dashboard`, run
`MIX_ENV=test mix run ../../scripts/check_dashboard_usage.exs`. Disposable fixtures
measure authorized full/narrow creation cohorts and bounded refusal at
100/1,000/5,000 workflows (three attempts each), with no dispatch or paid providers.
Native tests cover both stores, scopes/read denial, filters/pagination, verified
zero versus missing usage, corrections, late settlement, superseded attempts,
integer overflow, attempt bounds, ownership races, coherent concurrent reads and
rollback. The accounting abrupt-VM fixture and full restore fixture now query usage.
SDK tests settle/correct real fixture attempts through the public API; dashboard host
and browser checks cover coverage, refresh/reconnect, revocation and mobile layout.
Use `scripts/check_d3_release.py` for combined recovery, packaging and browser
qualification on one frozen candidate. See the [usage contract](design/usage-observability.md).

## D4 API telemetry

From `packages/loom_dashboard`, run
`MIX_ENV=test mix run ../../scripts/check_dashboard_telemetry.exs`. The disposable
ETS/Mnesia fixture compares enabled/disabled telemetry on 1,000 empty-store list
reads and 8,000 calls from 16 concurrent callers, verifies exact counter increments
and fixed table size, and measures authorized reads, rendering and Prometheus export.
It writes `/tmp/loom-d4-telemetry.prom` for independent parser/scrape inspection.
Native tests cover all 18 instrumented APIs, bounds, errors, privacy, permissions,
concurrent histogram consistency and supervisor lifetime. SDK tests include real
workflow submission/replay; host and browser tests add scrape/session authority,
revocation, refresh, keyboard disclosures and mobile layout. The restore fixture
asserts fresh metrics after restoration and abrupt restart alongside retained usage.
The [telemetry contract](design/api-telemetry.md) records boundaries and measurements;
combined qualification remains `scripts/check_d3_release.py` with `CHROMIUM_PATH`
pointing to the installed browser when Playwright's default executable is absent.

## D5 runtime local worker capacity

`loom_capacity_tests` exercises ETS/Mnesia revision-bound changes, strict payloads,
actor/scope isolation, concurrent edits, current permission after queuing, caller
loss, immutable receipt replay and owner restart. Controlled leases prove that
shrinking/pausing never grants queued work above the ceiling through either release
or owner death. Three child VMs qualify an abrupt acknowledged pause, a changed boot
default and full backup restore without reapplying old receipts. Store/import tests
cover schema-4 upgrade/restore, schema-5 readiness, preserved workflows and receipts.
The SDK test pauses a real deterministic workflow and resumes it once through the
public API. Run `scripts/check_d3_release.py` for the combined release candidate;
no paid providers or user preview databases are used. See the
[runtime capacity contract](design/runtime-capacity.md).


Dashboard capacity coverage lives in `packages/loom_dashboard/test/capacity_test.exs`
and `examples/dashboard_host/test/capacity_test.exs`. It checks separate opt-in,
strict input and server-owned identity, shared versus isolated instance limits,
pause/resume, stale previews across filters, current permissions, asynchronous
single-flight dispatch, interrupted callers, passive receipt links and workspace
changes. The browser suite checks required-reason drafts through refresh,
keyboard confirmation, mobile layout and historical receipts after resume/reconnect.
It uses a disposable host and restores the positive ceiling before finishing.


## D5 runtime outstanding-operation admission

`loom_outstanding_control_tests` covers durable limits/receipts, owner and transaction
wait authority, atomic admission ordering, last-slot races, existing and legacy
reservations, corrupted settings and three-VM abrupt recovery/restore. Store/import
fixtures cover schema-4/5/6 migration to 7 and empty/readiness rules. The SDK
`outstanding_capacity_test.exs` exercises a running workflow's next step and a
previously queued reservation through runtime closure/reopening. Dashboard host
capacity tests confirm that the reservation panel reflects the current setting
across shared scopes while worker controls and a separate instance remain independent.
Run `scripts/check_d3_release.py` for combined qualification on disposable data.


Dashboard admission tests live in
`packages/loom_dashboard/test/outstanding_capacity_test.exs` and
`examples/dashboard_host/test/outstanding_capacity_test.exs`. They exercise independent
opt-in and worker drafts, finite/zero/explicit-unlimited validation, frozen server
identity, stale changes, current authority, instance switching, passive historical
receipts, interrupted workers and a real workflow denied after UI closure with no
automatic retry after reopening. Chromium checks all three limit choices, preserved
fields, keyboard confirmation, desktop/mobile overflow and passive receipt reload and
reconnect. It uses a disposable host and restores unlimited admission before finishing.


## D5 runtime budget administration

`loom_budget_control_tests` covers ETS/Mnesia revisions, immutable scoped receipts,
independent worker/admission controls, concurrent commands/admissions, serialization
while disabled, zero-cost work, workflow ceilings, held reservations and corrected
charges, unknown disabled-period history, authority after owner/store waits, caller
loss and unsupported settings. Three VMs qualify abrupt changes, differing boot
limits, retained charges/reservations and a full backup restore. Store/import tests
cover schema-6 migration to 7 and unchanged readiness rules. The SDK `budget_test.exs`
checks live queued/running workflows, late settlement while disabled, cumulative
spend and continuation-mode compatibility. `scripts/check_d3_release.py` qualifies
the combined candidate without contacting the user's running previews or providers.


Dashboard budget coverage lives in `packages/loom_dashboard/test/budget_test.exs`
and `examples/dashboard_host/test/budget_test.exs`. It checks separate host opt-in,
native management/observation, exact integer bounds, hidden disabled amounts with
preserved finite values, frozen drafts and server identity, stale changes, cross-scope
settings, independent worker/admission drafts, passive receipt links, interrupted
callers and workspace changes. The budget-enabled host suite also submits a real
cost-bearing operation after a confirmed zero budget and verifies denial without
automatic retry when the ceiling is raised. Chromium exercises finite/zero/disabled
previews, draft persistence, keyboard confirmation, desktop/mobile layout and passive
historical receipt reload/reconnect. Its disposable host restores the original budget;
user previews and provider accounts are untouched.


## D5 recurring workflow schedules

Native `loom_schedule_tests` covers strict UTC interval schemas, skip/coalesce
boundaries, backward-clock protection, receipt identity, scoped reads/permissions,
manual triggers, competing administration revisions, paused/automatic behavior,
revoked submit/owner authority and both owner-loss windows on ETS and Mnesia.
Store tests add schema-7 migration to 8 while preserving budgets and retaining a
pre-migration backup. SDK `schedule_test.exs` executes deterministic workflows,
checks history pagination and demonstrates explicit enabling after paused creation.

From the repository root run `python3 scripts/check_host_recurring_schedule.py`.
Four disposable VMs verify durable automatic intent before submission, actual
workflow creation before occurrence acknowledgement, observation of that workflow
with revoked submission authority, passive receipt replay and full backup/restore.
The fixture holds a Mnesia schedule-row lock to stop acknowledgement; it uses exact-key
workflow reads because namespace scans intentionally wait on that write lock.
It restores a paused schedule with identical history and proves later acknowledgements
are outside the backup's recovery point. The combined release qualification includes
this stage; no provider account or existing preview store is contacted.

Dashboard `schedules_test.exs` exercises approved paused creation, polling-preserved
forms, malformed fields/catalogs, stale revisions, template changes, separate host
and native authority, read-only receipts, workflow-link redaction, actor/scope
isolation, pagination, single-flight dispatch, caller loss and explicit identical
retry. Browser qualification creates a paused local fixture, confirms one manual
occurrence and one automatic occurrence, pauses it, checks linked runs, reloads and
reconnects historical receipts, switches workspace and captures desktop/mobile
screenshots. The browser owns a disposable database and never changes a user preview.

## D6 product evidence

Run `python3 scripts/check_code_inspection.py` from the repository root for a fresh
Mix consumer with Loom Code and the dashboard. It uses a temporary Git repository,
deterministic coding agent and generic non-coding workflow, then renders both through
the same bounded panel contract. It checks escaped text, recorded immutable diffs,
validation/unknown outcomes, product/native revocation, disabled Git helper canaries
and unchanged workflow state/publication. Dependencies use the normal Hex cache or
network. No provider calls or preview data are involved.

Focused tests are `packages/loom_dashboard/test/inspection_test.exs`,
`examples/dashboard_host/test/inspection_test.exs`, and the inspection cases in
`packages/loom_code/test/workflow_test.exs`; run each through its package's `mix test`.
Chromium checks non-coding panel rendering, keyboard disclosure persistence and mobile
fit. The combined release runner now includes the shared-consumer stage: 28 stages.
See the [product inspection contract](design/product-inspection.md) for bounds and
current limitations. D6 is not closed by this first slice.

## D6 candidate patch export

Run `python3 scripts/check_code_inspection.py --artifacts-dir /tmp/loom-patch-check`
from the repository root, choosing a new output directory. This uses disposable
repositories and local Codex/Claude fixture executables, applies each candidate patch
to its recorded base and verifies the resulting tree. The generic artifact renderer
shows the same byte size and SHA-256; revoked native/product access clears metadata
and denies saved requests. It makes no live model calls or preview changes.

Inspect `codex/candidate.patch` and `codex/candidate-patch.json` under that directory;
`sha256sum` and `wc -c` should match the manifest. The Code test suite also covers
binary content, deletion/modes/symlinks, empty exports, size limits, native omission,
invalid identities, replacement objects, disabled helpers and mid-read revocation.
See [candidate patch export](design/candidate-patch-export.md) for host wiring and
retention limits. This helper adds no HTTP route to the non-coding preview.

## D6 OpenCode step usage

Run `python3 scripts/check_code_inspection.py --artifacts-dir /tmp/loom-opencode-check`
with a new destination, then open `opencode/model-activity.html` there. The styled
static report shows 123 input, 16 cache-read, 7 cache-write, 11 output and 2 reasoning
tokens with scope **step**. Qualification also asserts that the retained attempt
report and workflow total remain Unknown. Codex and Claude reports and all three
candidate patches are saved alongside it. The scripts use local deterministic
executables, never an installed model CLI, and do not add preview runs.

See [OpenCode token reporting](design/opencode-token-reporting.md) for the pinned
source profile and unknown-coverage boundary. Unit checks additionally exercise
zero/missing/invalid counters, overflow, unsupported shapes, repeated reports,
failed process exits, redaction and safe dashboard rendering.

## D6 approval navigation

`Loom.events/4` now supports a bounded type filter before pagination; native
`filtered_events_test_` exercises sparse filtered pages, unchanged gate identity and
revoked/scoped reads on ETS and Mnesia. SDK `loom_test.exs` covers the public contract.
Dashboard `approvals_test.exs` covers escaped history and exact candidate attempts.
Host `approvals_test.exs` executes real approval/rejection and nine-gate workflows,
then checks bookmarks, pagination, current-state links, passive reloads and revoked
access. `LOOM_EVENT_HISTORY_LIMIT=2 mix test --only retention` in the host also drives
work after an approval to expire that specific decision and verifies no substitution.

The shared Code inspection consumer explicitly rejects its disposable candidate and
inspects the resulting history without publishing. Chromium tests candidate evidence
links, keyboard history selection, saved disclosure, reload/reconnect, section links
and desktop/mobile layout. The 28-stage release runner includes these checks; all
fixtures stay isolated from the user's preview. See [approval history](design/approval-history.md).

## PostgreSQL dashboard host

`python3 scripts/check_postgres_dashboard.py --output /tmp/loom-dashboard-postgres-check`
provisions isolated databases for host integration, retention, lifecycle, effect
recovery, retries, repairs and the existing browser checks. It requires the dashboard
Node/Playwright dependencies as well as the PostgreSQL toolchain, and retains logs
and screenshots. The main host instance and business receipts use PostgreSQL;
Sandbox and explicit ephemeral test instances remain ETS. See the
[checkpoint and evidence](pg4-dashboard-host.md). Existing Mnesia restore checks
remain separate until PostgreSQL restore qualification in PG-6.

## PostgreSQL embedded host

`python3 scripts/check_postgres_embedded.py --output /tmp/loom-embedded-postgres-check`
qualifies the two-instance example, fresh path/pinned-Git consumers, and four
packaged release boots against disposable PostgreSQL databases. It checks missing
schema rejection, runtime DDL denial, whole-host shutdown after pool or either
instance owner loss, and receipt/gate recovery after an abrupt VM halt. Mnesia
stays stopped throughout PostgreSQL execution. The release runner includes this
gate alongside the legacy consumer profile. See the
[PG-4 embedded record](pg4-embedded-host.md) for evidence and limits.

## PG-5 offline legacy export

```sh
python3 scripts/check_legacy_export.py --output /tmp/loom-pg5-export-check
```

This creates a disposable full schema-9 Mnesia backup using the dashboard restore
fixture, exports it with the standalone OTP 29 tool, and verifies exact row/schema
round trips with an independent test decoder. It covers two instances, host state,
lossless tagged values, repeatability, missing/unsupported source state, corrupt or
incomplete bundles, duplicate keys, and bounded reader rejection. Private temporary
backups and bundles are removed; logs and sanitized summaries remain. The release
runner includes this gate. No PostgreSQL target is created or activated; see the
[checkpoint record](pg5-offline-export.md) for the remaining PG-5 boundary.

## PG-5 PostgreSQL archive staging

```sh
python3 scripts/check_postgres_staging.py --output /tmp/loom-pg5-staging-check
```

This exports a disposable real dashboard backup, explicitly installs the private
staging schema, and tests resumable archive transfer against fresh PostgreSQL
targets. It kills a VM after its first uncommitted row and drops a confirmed COMMIT
reply. Exact byte preservation, replay/conflict behavior, private grants, schema
drift and inactive ownership are checked. Partial and complete transfers remain
`importing`, with no workflow/control initialization or activation. Native SQL
projection and engine preflight have separate gates below; host verification
remains a later PG-5 checkpoint. See the
[staging evidence](pg5-archive-staging.md); the main release runner includes this gate.

## PG-5 native PostgreSQL projection

```sh
python3 scripts/check_postgres_projection.py --output /tmp/loom-pg5-projection-check
```

This extends the disposable staging fixture with all twelve logical record families,
large accumulated collections, exact original-backup/native-SQL comparison, projection
crash and lost-COMMIT recovery, concurrent replay, corruption detection and rejected
orphan/unknown-atom/oversized sources. Source and target remain inactive throughout
projection, with declared host migrations and semantic validation still pending.
The main release runner includes this gate. See the
[projection checkpoint](pg5-native-projection.md) for boundaries and evidence.


## PG-5 read-only engine preflight

```sh
python3 scripts/check_postgres_semantics.py --output /tmp/loom-pg5-semantics-check
```

This disposable qualification projects a real backup, then checks engine preflight,
concurrent reads, unchanged table fingerprints and rejected checksum-valid sources
with altered semantics. It includes paused schedules, control and bulk receipts,
report digests, original import provenance and counter floors. Host authentication,
public-view comparison and activation remain separate gates. The combined release
runner includes this check. See the [preflight checkpoint](pg5-engine-preflight.md).


## PG-5 full offline migration rehearsal

```sh
python3 scripts/check_postgres_migration.py --output /tmp/loom-pg5-migration-check
```

This gate migrates a complete disposable two-instance dashboard host, compares
public views without ownership, checks current authority inputs and original
signatures, injects activation crashes/lost COMMIT replies, rehearses pre-execution
abort and source restore, and reopens the imported SQL host in two fresh VMs.
Forged approvals and enabled schedules with valid export checksums must fail
activation. The combined release runner includes the gate. See the
[completion procedure and exact supported profile](pg5-migration-rehearsal.md).
PG-5 is closed on this fixture evidence under the user's 2026-09-24 decision to
start PostgreSQL fresh and discard legacy test data. The preview import gate is
waived; future optional legacy transfers need their own deployment-specific rehearsal.
