# Dashboard host

A small Phoenix application embedding `loom_dashboard`, the SDK and one durable
Loom instance backed by PostgreSQL by default. Deterministic draft → review → host-approval workflows demonstrate
running, completed, failed, rejected and waiting states. No paid agents are called.

New users should follow [Getting started](../../docs/getting-started.md), which
fetches dependencies and selects a separate tutorial state directory. The commands
below use the default preview state; reuse it only when that is your intended database.

```sh
# From the repository root; init is needed only once.
python3 scripts/preview_postgres.py init
python3 scripts/preview_postgres.py start
python3 scripts/preview_postgres.py prepare
python3 scripts/preview_host.py configure
python3 scripts/preview_host.py run --port 4116
```

Open **http://localhost:4116/** for Overview, or **http://localhost:4116/loom** for Runs. Automatic seeding is disabled; the initial
preview is empty. Compiled CSS and JavaScript are included; this
requires neither Node nor a Tailwind build. Click **Start a sample run** to watch
steps progress into the approval gate. That action belongs to this demo host.
After completion, select **draft → Retained attribution → Report history**. The
sample deployer retains two synthetic model identities and corrects input tokens
from 123 to 125. The retained attempt/workflow totals show 125; rolling activity
keeps its original 123. The history records who changed it and why, and stays open
through live refresh. Existing runs are not backfilled. See the generic
[host reporting contract](../../docs/internal/design/attempt-reports.md).

Optional `LOOM_EVENT_HISTORY_LIMIT=1000` enables a pinned event window for new runs.
Older runs keep their original policy. The dashboard marks expired history and
recovers stale event URLs. The deterministic retention fixture uses a disposable
database: `LOOM_EVENT_HISTORY_LIMIT=2 mix test --only retention`.
The sample requires Python 3 and streams 12 deterministic process records into the
draft attempt's **Live activity** panel. A synthetic secret is replaced before
storage. Use pause/resume, search and level filters, or reconnect while it runs.
The fixture redactor handles only its known synthetic token; production hosts own
their redaction policy. No paid provider is invoked.
The demo also enables **Approve step**, **Reject step** and **Cancel run** with
explicit confirmation and a required cancellation reason. Other hosts remain
read-only unless they opt into these callbacks.

On **Runs**, select up to 20 running or approval-waiting rows, choose **Review
cancellation**, review every target and enter a reason. Selection survives filters
and pagination. Confirmation shows individual accepted/rejected outcomes while
the page stays responsive. Save the resulting `batch` URL to reopen its durable
receipt; reload only reads outcomes, and **Continue this batch** explicitly resumes
pending items. Changing workspace clears unconfirmed selection. Closing the batch
does not delete its receipt. See the [bulk contract](../../docs/internal/design/bulk-cancellation.md).

On **Runs → Local worker capacity**, choose **Change limit**, enter a reason and
review the exact instance/revision before confirming. Set 0 to pause new local
worker starts, then explicitly set a positive limit to resume eligible queued work.
Active work continues; suspended workflows still need their own continuation.
Studio and Review share this ceiling; Sandbox uses a separate instance. The demo
operator has instance administration rights. Production hosts must grant these
separately from workflow permissions. Save the `capacity` URL to read the accepted
receipt; older receipts show their historical change beside the current setting.
Reload and reconnect never reapply a receipt. This setting persists across restart;
changing the startup default does not replace it.

On **Runs → Outstanding operation capacity**, choose **Change admission limit**.
Select **Finite limit**, enter 0 and a reason, then review and confirm closure.
Newly ready operations fail admission while existing queued work can continue.
Choose a positive finite limit or explicitly select **Unlimited** to reopen admission;
this does not retry previously denied work. Studio and Review share the setting;
Sandbox is independent. The `outstanding` URL preserves the historical receipt
without replaying it. This editor has its own opt-in and native administration
permission, separate from the local worker limit.

The **Recovered draft · Outcome check** sample simulates losing a response after the
host recorded its result. Select **Check outcome** to recover that evidence. The
attempt settles while the run stays suspended; inspection does not resume or retry.
Then **Resume workflow** explicitly continues the remaining steps with the recovered
draft preserved and the original deadline, budget and attempt limits.
The fixture writes its draft and receipt atomically in the configured durable store
using `Loom.Effects`. Evidence survives an abrupt host restart. The 4096-operation
ledger refuses new admissions at capacity and never evicts cancellation fences.
Missing older Agent evidence stays unknown; it cannot be recovered retroactively.

The **External draft · Stop work** fixture simulates a running external operation.
Choose **Stop external work** to request cancellation. Its host ledger retains
whichever completion/cancellation result wins; late completion cannot overwrite a
cancelled receipt. The UI records the request separately from the observed outcome,
keeps the run suspended, and does not claim resource cleanup. No real remote process
or paid provider is used. The fence protects only the host's transactional
draft write. It does not fence remote network calls or deliver an outbox. See the
[host effect boundary](../../docs/internal/design/host-effect-boundary.md).

The **Remote draft · Submitted work** sample uses the optional `submit/2` adapter.
A host-owned task simulates asynchronous work; the callback returns a durable admission
receipt and an opaque work reference. **Check outcome** recovers the finished draft.
The **Remote submission** panel shows acknowledgement status without revealing the
reference. The `remote_lost` test profile drops the acknowledgement and recovers by
original identity. No network provider is called; this qualifies the adapter lifecycle,
not a production remote transport or a worker that survives host VM termination.

Select a completed operation attempt to open **Artifacts → Execution report · JSON**.
The host generates an attachment from the available bounded output and rechecks
the session, native attempt read and artifact permission on every download.
Open **File details** for its exact byte count and SHA-256 checksum; compare these
with the downloaded file (`wc -c` and `sha256sum` on Linux). The disclosure stays open
through live refreshes and fits mobile. Oversized public output shows **Omitted from
this report** with no link. Saved links cannot bypass revocation or cross workflow/step/attempt
boundaries. See [availability and lifecycle](../../docs/internal/design/artifact-availability.md).
This report fixture does not store artifact bytes or recover omitted full outputs;
production hosts supply their own scoped catalog and authenticated download routes.

This loopback-only fixture automatically grants its demo operator session. Real
products replace `DashboardHost.Access`, `Policy` and the demo session plug with
their own authentication and authorization; see the [integration guide](../../packages/loom_dashboard/README.md).

Use a separate PostgreSQL database for independent deployments. Change the
preview launcher listener with `--port 4106`; direct Mix/release startup instead
reads `PORT=4106`. Seed data is added only when explicitly enabled with
`LOOM_DEMO_SEED=true`. Restart suspends unfinished work for reconciliation.

## PostgreSQL profile

Run the isolated PostgreSQL qualification from the repository root:

```sh
python3 scripts/check_postgres_dashboard.py --output /tmp/loom-dashboard-postgres-check
```

This requires Docker Compose, OpenSSL, Erlang/OTP 29, Elixir/Mix, Python 3, Node,
Playwright and its browser (or `CHROMIUM_PATH`). It provisions a unique local
PostgreSQL container and separate databases for the host suite, retention, lifecycle,
four crash-recovery fixtures and browser checks. It retains sanitized logs and
screenshots, then removes its container/databases. No model provider is used.

To run against a separately provisioned database, supply `LOOM_PG_HOST`,
`LOOM_PG_DATABASE`, `LOOM_PG_USERNAME`, `LOOM_PG_PASSWORD_FILE` and
`LOOM_RECEIPT_KEY_FILE`, plus optionally `LOOM_PG_PORT` (default 5432).
`LOOM_PG_PASSWORD` remains supported when no password file is configured; a missing
or invalid configured file never falls back to that environment value. `LOOM_PG_TLS=verify` is the default;
`LOOM_PG_TLS=local` permits plaintext only on literal loopback addresses. Supply
credentials through trusted runtime configuration, never workflow inputs.

Before startup, use the migration role to call `Loom.Postgres.migrate/1` and
`Loom.Postgres.grant_runtime/2`, then apply the host's
[business schema](priv/postgres/0001_host_effects.sql) and [administration schema](priv/postgres/0002_administration.sql) in order. These migrations grant
DML to `loom_runtime`. Startup uses the runtime role, validates Loom's schema and
checks the host tables; it never creates missing tables or switches backends on
failure. The setup in `scripts/database.exs` is restricted to the disposable
qualification databases.

The primary workflow instance, effect ledger, drafts and original submission
acknowledgements use the same PostgreSQL database. Draft mutation and completion
receipt share the explicit `Loom.Effects` SQL transaction. Acknowledgement replay
returns the original saved result, including after completion. Studio and Review
share that durable instance; Sandbox remains explicitly ephemeral ETS.
The host supervises its pool and stops dependent services before closing it.

PostgreSQL is the only durable profile. Legacy selection is rejected. Existing
Mnesia data requires the offline exporter/importer; runtime startup never imports it.

## Test or release

```sh
# From the repository root: disposable SQL host, recovery and browser suites.
python3 scripts/check_postgres_dashboard.py --output /tmp/dashboard-check

# Release commands run in the host project.
cd examples/dashboard_host
MIX_ENV=prod mix release
# Supply the PostgreSQL and secret-file variables described above.
PHX_SERVER=true _build/prod/rel/dashboard_host/bin/dashboard_host start
```

The PostgreSQL runner supplies disposable migrated databases. Releases contain no Mnesia application.
It serves dashboard assets from the dependency's `priv` directory and its own
prebuilt Phoenix/LiveView client. Browser and isolated Git consumer/release checks
are documented in the repository [testing guide](../../docs/internal/testing.md).

The **Operation capacity** panel shows reservations held by unresolved work and
released after **Check outcome** records a terminal result. Hosts can set
`capacity: %{max_outstanding: n}` on their Loom instance; this fixture reads its
optional `:dashboard_host, :capacity` application setting. The abrupt recovery
script uses a ceiling of three and verifies it remains full across VM exit, then
admits fresh work after recovery. Normal browser seeds retain the unlimited default.

For the opt-in budget fixture, start with a fresh migrated PostgreSQL database and
`LOOM_BUDGET_MICROUNITS=1000000`. Existing unaccounted history deliberately blocks
budget admission. The extra **Usage report · Pending receipt** sample reaches its
gate with unknown usage; **Check usage** records seven test microunits while preserving
the draft and gate. Local read-only fixtures report verified zero. These are explicit
fixture amounts, with no providers, real currency or API calls.

Run `LOOM_BUDGET_MICROUNITS=1000000 mix test` to include budget LiveView coverage
(the default suite excludes that opt-in case). For browser coverage set
`LOOM_CHECK_BUDGET=1` against the budget-enabled disposable host. The recovery script
now uses three VMs and two abrupt exits to retain both charges and unknown reservations.

## Backup and restore qualification

Run `python3 scripts/check_postgres_operations.py --output /tmp/loom-operating-check`
from the repository root. It validates logical, physical and point-in-time restores,
receipt replay, ownership loss, outages and uncertain commits on disposable persistent
PostgreSQL storage. Legacy source restore remains separately qualified by
`check_pinned_legacy.py` at the old runtime pin.

## Verified retry fixture

**Retryable draft · Verified retry** creates a durable cancellation fence before any
draft write. **Check outcome** verifies retry-safe evidence; **Retry operation** then
creates a separate attempt that verifies the old fence before writing its draft.
Both attempts and their costs remain visible. This is a local transactional fixture,
not a guarantee about arbitrary external APIs. Run `python3 scripts/check_host_retry.py`
from the repository root for three-VM/two-abrupt-exit qualification without providers.


The verified retry fixture also offers **Retry in 1 minute** after inspection.
Confirm its exact due time, reload to inspect the saved schedule, or use **Cancel
retry schedule** before activation. `python3 scripts/check_host_scheduled_retry.py`
qualifies pending schedule discovery after abrupt VM exit, one new fenced attempt
with separate charges, and consumed receipt replay after another exit. It owns all
its temporary databases and makes no provider calls.


## Repair progress fixtures

The **Repair guard** runs demonstrate a repeated candidate, changing candidates with
unchanged progress, and already satisfied output. Select `repair-2` to inspect the
reason, persisted count and fingerprints; follow its source-step link for evidence.
`python3 scripts/check_host_repair.py` uses three disposable VMs and two abrupt exits
to qualify retained repair counts/usage, reverified source evidence and a repeated
candidate stop after continuation. The test preserves its fixture receipt signer;
production receipt authority remains the host's responsibility. No LLM is invoked.

## Executor inventory demo

**Remote executors** shows four labelled deterministic examples: healthy, degraded,
stale and missing-heartbeat reports. These are synthetic observations, not real
remote workers or inferred operation health. Inventory is scoped independently of
workflow filters; stale/missing reports have unknown current capacity. The host's
`ExecutorInventory` implements the public SDK callback and policy can revoke its
visibility separately from workflow reads. The authenticated remote-host example
qualifies real loopback receiver observations separately.

## API telemetry demo

The demo enables native `telemetry: true`. On Runs, expand **API telemetry** to see
instance-wide API call outcomes and mean latency. It covers every fixture scope
and ignores the workflow time range; metrics reset on instance supervisor restart.
The loopback-only fixture endpoint `/demo/metrics` returns Prometheus text using
`Loom.Telemetry.prometheus/2`. It resolves the current demo session, rechecks
`:observe_telemetry`, accepts a text Accept header and disables response caching.
Tests revoke this permission through `:allow_telemetry` without hiding readable
workflows. Real hosts must replace the demo session with their scrape identity and
administrative policy; no scrape route is mounted by the dashboard library itself.
See the [telemetry contract](../../docs/internal/design/api-telemetry.md).

## Workspace selector

Application/environment labels come from runtime `:service_identity` configuration.
Set `LOOM_APPLICATION_NAME` and `LOOM_ENVIRONMENT` before starting the host; their
local demo defaults are `Dashboard demo` and `Demo`. The labels describe the
application that supplies the workflow catalog. They are separate from the saved
workspace display name and do not change native scope IDs. Compose forwards both
settings; see [local configuration](../../docs/docker-compose.md#application-and-environment-labels).

The dashboard now offers **Studio demo**, **Review workspace**, and **Sandbox ·
separate instance**. Studio and Review use different native resource scopes in the
same durable instance. Sandbox uses its own ephemeral ETS instance and resets when
the host restarts. Each extra workspace has a deterministic review fixture; no
model calls are made. The demo submission form and `/demo/metrics` still target
Studio. Artifact report links include their workspace and recheck its current
membership, native attempt access and artifact policy when downloaded.

`DashboardHost.Access` implements the optional `navigation/1` and `resolve_target/2`
callbacks. Its loopback fixture identity and membership are demonstrations; real
hosts must consult their own current account authority. See the
[navigation contract](../../docs/internal/design/host-scoped-navigation.md).

## Persistent preview database

From the repository root, provision the dedicated local PostgreSQL preview database:

```sh
python3 scripts/preview_postgres.py init
python3 scripts/preview_postgres.py start
python3 scripts/preview_postgres.py prepare
python3 scripts/preview_postgres.py status
python3 scripts/preview_postgres.py stop
```

`init` runs once. It creates an owner-only state directory at
`examples/dashboard_host/data/postgres-preview` (ignored by Git), independent
migration/runtime passwords, and a non-secret `manifest.json`. PostgreSQL uses the
pinned 18.6 image, a persistent bind mount, durability enabled, and a loopback-only
port selected at initialization. Use `init --port 55435` to choose a fixed port,
or `--state /absolute/persistent/path` on every command for another state directory.
A disk filesystem is required; the selected rollout uses the local NVMe SSD.
Docker access, Python 3, `findmnt`, and the existing Elixir build are required.

`start` creates or restarts the owned container and waits for readiness; repeated
starts preserve its identity. Docker restarts it after daemon restarts unless it
was explicitly stopped. `stop` preserves the container, database, and credentials.
There is deliberately no data-destruction command. The state directory is persistent
application data: do not delete it during build cleanup, and retain its credentials
with any database backup. Docker administrators can access container credentials.

`prepare` explicitly runs core migrations and checksum-tracked host schema setup,
then verifies the restricted runtime role. It is repeatable and requires the database
to be running. It starts no dashboard or Loom instance. Run it during maintenance,
with the host stopped; runtime startup never performs migrations. Configuration or
container ownership mismatches fail closed, and status output contains no passwords.
An interrupted first initialization leaves its files intact and refuses to overwrite
them; inspect that directory before retrying with a new empty state directory.

After database preparation, `python3 scripts/preview_host.py configure` creates
`receipt.key` (32 random bytes encoded as 64 hex characters) and a non-secret
`runtime.json` binding its fingerprint to the database identity. Repeating configure
retains the key; missing or changed key material after configuration is an error.
Back up this key with the database: it is required to retain approval authority.
Secret files must be regular files with no group/other permissions (normally 0600).
The host reads secrets at startup, outside the release configuration provider.

`python3 scripts/preview_host.py run --port 4116` runs the host in the foreground;
Ctrl-C stops it. The launcher passes only runtime credential/key file paths and
forces seeding off. It neither starts the database nor runs schema migrations.
Missing credentials, key, schema, or database availability fail startup. Imported
stores retain their recorded authority; any configured key must match it. Explicit
fresh hosts require a private receipt key file.

Before cutover, verify the prepared preview with `python3 scripts/check_preview_rollout.py`
while no other host owns that PostgreSQL instance.
It uses port 4116 by default, retains one deterministic smoke workflow, checks its
model report/effect/approval receipts, and verifies browser reads and exact replay
across a controlled restart. Both temporary hosts stop when the check finishes;
the database and evidence under `/tmp/loom-pg7-step3-*` remain. Supply
`CHROMIUM_PATH=/path/to/chrome` if Playwright's bundled browser is not installed.
Repeated runs reuse the exact smoke workflow; unrelated populated databases are
rejected. This verifier is for the prepared preview before cutover, not a general
production health check.

The product preview uses the persistent PostgreSQL database; the launcher above
serves it at `http://localhost:4116/loom/overview` by default. The earlier PG-7
[rollout checkpoint](../../docs/internal/pg7-fresh-rollout.md) records its migration
evidence and historical process details. Recover forward on PostgreSQL; the
preserved old Mnesia store is not a live fallback.
Existing Mnesia preview state is not imported. Validate independently with
`python3 scripts/check_preview_postgres.py` and
`python3 scripts/check_preview_runtime.py`; both use and clean up separate persistent
test databases under `_build`. The second check boots isolated VMs without HTTP or
workflows and verifies defaults, authority persistence and failed startup cases.

## Bulk retry demonstration

On a fresh demo store, **Bulk retry · First draft** and **Bulk retry · Second draft**
start suspended. Open each run and confirm **Check outcome** to verify that retry
is safe. Return to Runs, choose **Retry verified attempts**, select both rows,
review their original attempt IDs, and confirm with a reason. The saved batch URL
shows accepted/rejected/pending outcomes; reload does not submit more retries.
These deterministic fixtures use no LLM calls. The demo host opts into both bulk
operations; real hosts must supply their own current authority checks. Existing
demo stores are not reseeded automatically.


## Runtime budget demonstration

On Runs, find **Instance operation budget**, below the worker and admission controls.
Choose **Change budget**, select **Finite budget** or **Disabled**, enter a reason,
then review and confirm. Disabled hides the amount field. Finite amounts are
cumulative microunits, including retained charges and held reservations. Zero still
allows free operations if earlier charges and reservations are zero; use admission
limit zero to stop all newly ready operations.

Disabling skips both instance and workflow budget checks for new operations while
preserving older accounting. The preview explains continuation-mode and unknown
history implications. Restore the reviewed finite value after testing. Existing
persisted settings win over `LOOM_BUDGET_MICROUNITS` on restart; use the editor to change
an existing store. Raising a budget does not retry already-denied work.

The saved `budget` link shows the accepted change and the current setting separately.
Reloading or reconnecting only observes. The demo operator opts in as an instance
administrator; real hosts must implement current `budget_actions/1`,
`authorize_action/3`, `:observe_budget` and `:manage_budget` authority. All demo
operations are local deterministic fixtures and make no LLM calls.


## Recurring schedule engine qualification

Run `python3 scripts/check_host_recurring_schedule.py` from the repository root to
exercise fixed UTC schedules through the public SDK. It prints four PASS boundaries
and a final passed JSON report after automatic/manual workflow submission, three
abrupt VM exits and full restore. All stores and operations are disposable local
fixtures. The dashboard schedule page supports approved-template creation, pause/resume,
manual trigger previews, passive receipts and occurrence links. See the
[SDK example](../../packages/loom_elixir/README.md#recurring-workflow-schedules).

## Try recurring schedules in the dashboard

Open `/loom/schedules`, choose **New schedule**, and select **Demo draft · local
fixture**. Keep the interval at 60 seconds, review the UTC first slot, enter a
reason, then **Review request → Confirm request**. The schedule is saved paused.
Close the receipt and choose **Trigger now**, add a reason and confirm. Its occurrence
history should show **accepted** with **View run**; the deterministic local draft
finishes without any provider/API calls. Reload the receipt URL to verify there is
still just one occurrence.

Close the receipt, **Resume schedule**, and confirm to allow automatic slots. After
one appears in history, **Pause schedule** and confirm to stop future automatic
claims. Already claimed work continues. Switch to Review or Sandbox to verify the
schedule is visible only in its originating workspace. Host callbacks provide the
approved template and action capabilities; see the dashboard package README for
read-only hosting and authorization requirements.

## Inspect product evidence

For **Evaluation details**, manually start a sample, select `draft`, then expand the
disclosure under **Product evidence → Draft evaluation**. It records `Demo content
check`, version 1, the draft-text fingerprint, source attempt and UTC time. Refresh
keeps those values unchanged. Select `review`: the inherited draft check keeps its
original attempt, while **Recorded review → Evaluation details** identifies the
separate `Demo reviewer`. Older runs show Unknown; no historical metadata is invented.

New evaluations also show **Evaluation environment** inside Evaluation details. The
sample includes **Synthetic image · no container**, marked **Declared**, to demonstrate
[image evidence](../../docs/internal/design/evaluation-dependencies.md) without starting
a container. Observed entries include Erlang/OTP, Elixir and Loom Elixir SDK versions. These are partial inventories
recorded during execution. Comparison's **Evaluation identities** includes both
inventories and flags matching/different/unknown environment evidence. Reloading
never fills missing legacy metadata with current host versions.

To compare, select `review`, open **Compare evaluations** below Product evidence,
then choose **draft · Attempt 1**. New samples show Same recorded evaluation for
carried draft checks and an added review panel. Old runs show Unknown provenance.
Reload to check the exact baseline bookmark; open Evaluation identities for both
recorded sources. Choose an attempt clears the comparison. This is read-only and
requires no recurring schedule or model call.

For retained accounting, manually start one sample run, select `draft` and inspect
**Retained token report**. Expand **Workflow token usage** below Approval history.
After draft/review finish, input/output totals are 123/11, cached input is 0,
cache-write input is 7 (already included in 123), and
reasoning usage stays Unknown. Reload/reconnect, then select `review` to see explicit
non-applicability. These are synthetic counts, not charges. Older runs remain unknown;
do not enable schedules or seed more runs to test this.

To inspect **Model and tool activity**, manually start one sample run and select
`draft`. The local fixture shows **Synthetic counts · no LLM**, a failed tool event,
and a report with 123 input, 0 cached input and 11 output tokens. **Reported models**
shows **Synthetic drafter · no LLM** and **Synthetic helper · no LLM**, separately
from configuration. The token row carries the same invocation identities. Pause/resume,
filter the raw activity and reload: the report should not duplicate. Select
`review`: usage is Unknown. Older runs are not backfilled. These are sample counts,
not real model usage or charges; no recurring schedule is needed.

For approval history, open the existing **Release notes · September** run, expand
**Approval history** below the graph and choose **Approved · accept**. The bookmark
shows the recorded actor and reviewed fingerprints; reload it, then try **View current
gate** and **View event context**. These links never issue a decision. If an approval
event has expired, the record stays unavailable even when the current gate is readable.
To inspect candidate navigation, manually start one sample run, select its waiting
approval and choose **Inspect review · recorded attempt**. The demo review identifies
itself as a fixture and leaves editorial quality Unknown. Keep recurring schedules
paused; none are needed for these checks.

Open the existing **Product brief** run and select **draft**. There is no need to
create or enable a recurring schedule to inspect evidence. Below its output, **Product
evidence** shows the recorded draft version, a content-presence check, explicit
**Unknown** editorial quality and expandable **Draft text**. Open the text, wait
for live refresh and verify it stays open. Select another step/attempt or workspace
to verify the panel follows the selected identity. Existing JSON downloads still
work independently. These are deterministic non-coding fixtures, not model evaluations.

The optional `attempt_inspection/2` callback supplies the same bounded report contract
used by `Loom.Code.Inspection`. Product permissions and native read permissions are
independent; the host's `:allow_inspection` fixture flag can revoke product evidence.
`python3 scripts/check_code_inspection.py` from the root validates an actual coding
candidate and a non-coding workflow through the same renderer without adding coding
application dependencies to this host.


## Product administration and signed webhooks

Host schema **2** adds PostgreSQL workspace configuration, command receipts and
webhook delivery records. On an existing preview, stop the host and run
`python3 scripts/preview_postgres.py prepare` before restarting it. Preparation
verifies the existing migration checksum and applies the additive migration; it
does not reset workflow data. Runtime credentials cannot create tables.

The local fixture account starts as workspace owner. Settings → General edits its
persisted display name. Organization adds/removes actor IDs and grants viewer,
operator or owner roles; the engine rechecks these grants. Viewers may inspect;
operators may submit and control workflows/schedules; owners also manage members,
webhooks and instance limits. This example still uses the documented local demo
session; production hosts must supply their authenticated session pipeline.

Webhooks freeze an approved workflow template and start disabled. An owner-only,
`Cache-Control: no-store` credentials response describes the signature contract.
The signing key is derived from the retained host authority and endpoint identity;
it is never embedded in the dashboard catalog. Signed requests to `/hooks/:id`
carry `{id, type, input}`, reject timestamps outside five minutes and limit bodies
to 64 KiB. An immutable event/command binding is stored before engine submission;
retry after an interrupted request recovers the same submission. Delivery history
links to the actual workflow. No outgoing message or email is sent.

Run the complete product qualification with
`python3 scripts/check_dashboard_product.py --output /tmp/loom-product-check`.
It creates a unique disposable PostgreSQL project, runs native scheduler and
LiveView tests, and exercises browser search, settings, signed delivery, cron and
responsive pages. `CHROMIUM_PATH` can select an installed Chromium executable.
