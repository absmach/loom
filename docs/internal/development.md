# Developing Loom

This guide is for changing the repository. To integrate Loom into another product,
start with [Embedding](../embedding.md). To operate a running host, use
[Operations](../operations.md).

## Toolchain and first build

The SDK declares Elixir 1.17+ and OTP 27+; recorded development qualification uses
Elixir 1.20.2 / OTP 29. Use the recorded toolchain when reproducing those results.
The native workspace uses rebar3 with `epgsql`, `pooler` and `opentelemetry_api` dependencies. You also
need Git and a shell. PostgreSQL integration runners require Python 3, Docker
(with Compose for the functional fixtures) and OpenSSL.

Loom Code development additionally requires Linux `/proc`, util-linux process
tools and a C compiler (`cc` or `CC`). Mix builds its process guard from
`packages/loom_code/c_src`; releases contain the compiled helper. Generic SDK and
dashboard users do not need that coding helper. Node/npm and Chromium are needed
only for browser tests or frontend asset work, not to serve packaged dashboard assets.

```sh
git clone https://github.com/absmach/loom.git
cd loom
rebar3 compile
python3 scripts/check_architecture.py
(cd packages/loom_elixir && mix deps.get && mix compile)
(cd packages/loom_elixir && mix run ../../docs/examples/first_workflow.exs)
```

The tutorial is a fast SDK sanity check with explicit ETS and no providers. The
root Rebar workspace contains `loom_core`, `loom_store` and `loom_trace`; it does not create
a standalone release or CLI. Mix consumers compile the sibling Erlang applications
through their own Mix entry points. Do not copy only one package directory out of
the checkout.

## Repository map

| Directory | Responsibility and entry points |
| --- | --- |
| `apps/loom_core/src` | Generic command validation/authorization, workflow execution, scheduling, queries and retained evidence. Start at `loom_control`, `loom_query`, `loom_instance`, `loom_project_coordinator`. |
| `apps/loom_store/src` | Store facade, explicit ETS, PostgreSQL pool/config/migrations/codec/ownership and SQL records. |
| `apps/loom_store/include` | Shared native record definitions in `loom_store.hrl`. |
| `apps/loom_store/priv/postgres` | Ordered SQL migrations; current schema 20. |
| `apps/loom_trace/src` | Optional OpenTelemetry propagation and execution spans. |
| `packages/loom_authoring/lib` | Workflow development commands, diagnostics and fixtures. |
| `packages/loom_airlock/lib` | Optional Airlock execution and gateway adapter. |
| `packages/loom_elixir/lib` | `Loom` facade, workflow builders, operation/policy behaviours, subscriptions and host helpers. |
| `packages/loom_server/lib` | Authenticated application/worker APIs, packaged PostgreSQL host and scoped worker discovery. |
| `packages/loom_client/lib` | Engine-independent application client and supervised remote worker runtime. |
| `packages/loom_dashboard/lib` | Phoenix LiveView components, navigation, authorized views and host callback contracts. |
| `packages/loom_dashboard/assets` | Dashboard CSS and browser hooks. |
| `packages/loom_code/lib` | Coding configuration, finite workflow, agent adapter, Git/process operations and product evidence. |
| `examples/embedded_host` | Minimal two-instance host and explicit pool/ownership lifecycle. |
| `examples/dashboard_host` | Runnable Phoenix host, demo operations, business SQL and authenticated-boundary examples. |
| `examples/remote_host` | Authenticated loopback sender/receiver and durable outbox example. |
| `scripts` | Focused integration/qualification runners and owned database fixtures. |
| `tools/legacy_mnesia_export`, `tools/postgres_import` | Isolated offline legacy migration tools; not runtime dependencies. |
| `docs` | Current usage guides; `docs/internal` holds current maintainer references and evidence; `docs/archive` holds history. |

Generated `_build`, `deps`, `node_modules`, native beams and the compiled process
guard are not source. Package/host lockfiles are versioned. Keep dependency changes
explicit and within the owning Mix/Rebar project.

## Make a change in the owning layer

Use [Architecture](architecture.md) to follow a request through the system. A
product-specific operation, provider integration or UI policy belongs in the host
or Loom Code, not the engine. Dashboard code uses the SDK; Loom Code may not bypass
it with native internal calls or store its own workflow lifecycle.

The [current roadmap](roadmap.md) makes agent authoring and operation a central
requirement. Keep discovery, schemas, diagnostics and authoring examples current
when adding public features. Mark proposed tooling explicitly.

For an engine/API change:

1. Identify the public command/query and its native validation, authorization,
   state owner and storage boundary.
2. Specify success, denial, stale revision and replay behavior before editing.
3. Keep state, events and receipts in the same transaction. Never perform network,
   process, file or host-policy callbacks inside a retryable database transaction.
4. Add only coverage that distinguishes the changed contract or regression.
5. Update the SDK builder/reference and affected host behavior if the public shape
   changes. Document storage/recovery compatibility explicitly.

For an operation/adapter change, version semantic changes, preserve original
operation identities and return correlated bounded results. Never turn an uncertain
failure into an automatic retry. See [Extending operations](adapters.md).

## Storage changes

PostgreSQL migrations are explicit administrative actions. Add a new ordered
migration instead of editing an already applied migration: checksums and structural
fingerprints detect drift. Update the supported schema contract and relevant
fixtures together. Reapply runtime grants when adding tables.

Preserve compatibility with retained rows and operation/receipt identities. The
codec rejects executable terms and unknown atoms, except the names of host modules
recorded with a run (`module`, `policy_module`), which a later host release may no
longer have; untrusted persisted data cannot select modules or intern other atoms.
Changes to projections must retain parity with authoritative payloads, authorization
and overflow behavior. A larger query limit is not proof of performance at that size.

Use disposable databases for tests. Do not apply schema changes or qualification
cleanup to a developer's persistent preview. `scripts/preview_postgres.py prepare`
is explicit preview administration; functional runners create their own namespaces
and containers.

## Dashboard development

Use the native preview below when editing host code. The [Compose quickstart](../getting-started.md) is the packaged local stack. For CSS/hooks or the example's bundled JavaScript:

```sh
(cd examples/dashboard_host && mix deps.get)
(cd packages/loom_dashboard && mix deps.get && npm ci && npm run build)
```

`npm run build` generates versioned dashboard CSS/hooks and the example host bundle.
Review those generated asset diffs with their source edits. Normal embedding serves
the prebuilt assets; it does not need a Tailwind setup. Use component tests for
rendering/formatting, host tests for authorization/stateful actions, and a browser
check when actual navigation, hooks or responsive behavior changes.

## User handbook

The [bundled handbook](../user/README.md) is the canonical end-user narrative.
Edit its Markdown, reader assets and SVGs, then run
`python3 scripts/build_user_guide.py` and commit the generated package assets.
Pandoc is needed only for editing/building the guide; installed dashboard hosts
serve the bundled files. Check stable chapter links, contextual help, mobile
layout and print output when changing it.

## Formatting and checks

From the owning Mix project, format changed Elixir files with `mix format` followed
by their paths; use `--check-formatted` to verify. Follow neighboring Erlang style
and preserve protocol map/record conventions. Run `git diff --check` for whitespace and `python3 scripts/check_docs.py` for local
documentation links and headings.

Choose focused tests from [Testing](testing.md). For example:

```sh
# Repository root: pure native protocol/supervision/store contracts.
rebar3 eunit --module=loom_protocol_tests,loom_job_sup_tests,loom_query_projection_tests,loom_store_generic_tests

# SDK project: one changed public contract.
(cd packages/loom_elixir && mix test test/storage_contract_test.exs)
```

Some native workflow tests need the PostgreSQL fixture installed by the engine
runner. Bare root `rebar3 eunit` is not the documented complete durable test setup.
A full release/import/operating matrix is a separately scoped task, not a default
check for every patch. Provider live tests require deliberate account/quota use.

## Review and documentation

Explain the user-visible behavior and why the change belongs in this layer. Report
which focused checks passed and any evidence limits; do not present older or
interrupted runs as current passes. Include a concrete before/after example for
state/replay changes. Preserve the user's data and unrelated working-tree changes.

Update current user guides when commands/configuration change, package references
when SDK contracts change, and the relevant design/decision only for structural
choices. Historical plans belong in `docs/archive`; retained qualification evidence remains dated history. Keep current
instructions free of removed standalone modules and Mnesia runtime APIs.

## Native dashboard preview

This optional development path runs the dashboard host with local Mix dependencies.
It is separate from the containerized user quickstart.

### Prerequisites

Use Linux with Git, Elixir/Mix, Erlang/OTP, Python 3, Docker and `findmnt` available.
The recorded development environment uses Elixir 1.20.2 and OTP 29. The SDK declares
Elixir 1.17+ and OTP 27+; matching the recorded environment avoids relying on an
untested minimum-version combination. Mix dependencies and the pinned PostgreSQL
image require network access on first use, or populated local caches.

Keep the checkout and preview state on a persistent disk filesystem. The preview
helper rejects `tmpfs`, `ramfs` and `overlay` state directories. Docker Desktop or
containerized development may need a suitable persistent Linux host directory.
The demo includes compiled browser assets, so Node and a JavaScript build are not
required to view it. No C process helper or coding-agent CLI is needed.

### 1. Get the source and dependencies

```sh
git clone https://github.com/absmach/loom.git
cd loom
(cd examples/dashboard_host && mix deps.get)
```

All subsequent commands in this walkthrough run from the repository root.
Keep the complete checkout: the example depends on sibling SDK and engine packages.

### 2. Create a separate local database

Use a dedicated state directory so this walkthrough does not reuse another preview:

```sh
LOOM_TUTORIAL_STATE="$PWD/examples/dashboard_host/data/tutorial"
python3 scripts/preview_postgres.py init --state "$LOOM_TUTORIAL_STATE"
python3 scripts/preview_postgres.py start --state "$LOOM_TUTORIAL_STATE"
python3 scripts/preview_postgres.py prepare --state "$LOOM_TUTORIAL_STATE"
python3 scripts/preview_host.py configure --state "$LOOM_TUTORIAL_STATE"
```

`init` creates a private directory, separate runtime/migration credentials and a
manifest, and selects a free database port. Run it once per new directory.
`start` starts the pinned PostgreSQL container with persistent storage. `prepare`
explicitly applies the engine and demo-host schemas and runtime grants.
`configure` creates the demo's receipt authority once and records its identity.
Repeated startup retains the same database and key; it never silently creates a
replacement key or migrates the schema.

The state directory contains database files and secrets. Keep it private and out
of version control. Do not delete or recreate `receipt.key` to fix a startup error:
retained approvals and effects depend on the original authority.

### 3. Start the host

```sh
python3 scripts/preview_host.py run --state "$LOOM_TUTORIAL_STATE" --port 4116
```

Open **http://localhost:4116/loom**. This command runs in the foreground. The demo
binds to loopback and supplies its own demo session; it is not an authenticated
public service. Choose a different `--port` if 4116 is already occupied.

The initial database is empty. Automatic seeding is disabled by this launcher.
Click **Start a sample run** and open the new row. Watch the draft and review steps,
then use **Approve step** when the approval gate is waiting. Confirm the action.
The run should reach **Completed**.

Open the draft attempt to inspect its input/output, activity and retained report.
The sample includes synthetic model attribution and token corrections. These are
fixture observations, not model billing. Download the execution-report artifact,
then reload the page to see that retained data is still present.

See [Using the dashboard](../dashboard.md) for filters, controls and recovery states.
The [demo README](../../examples/dashboard_host/README.md) describes additional
fixtures and opt-in host features.

### 4. Stop and reopen

Stop the foreground host with Ctrl-C; if the Erlang break menu appears, enter `a`
to exit. Then stop the database from another terminal at the repository root:

```sh
LOOM_TUTORIAL_STATE="$PWD/examples/dashboard_host/data/tutorial"
python3 scripts/preview_postgres.py stop --state "$LOOM_TUTORIAL_STATE"
```

Data is retained. To reopen it:

```sh
python3 scripts/preview_postgres.py start --state "$LOOM_TUTORIAL_STATE"
python3 scripts/preview_host.py run --state "$LOOM_TUTORIAL_STATE" --port 4116
```

Completed runs and receipts remain. Work interrupted before completion may reopen
as **Suspended**; Loom does not blindly repeat an operation that may have changed
external state. Follow [recovery guidance](../operations.md#recovering-interrupted-work).
Run `preview_postgres.py status --state "$LOOM_TUTORIAL_STATE"` for database status.
`stop` stops PostgreSQL, not the host, so stop the host first.
