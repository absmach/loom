# Getting started

For a containerized setup with the API, dashboard and a separate worker, use the
[Docker Compose guide](docker-compose.md). The manual walkthrough below remains
available for developing the embedded dashboard host.

This walkthrough runs the PostgreSQL-backed dashboard demo. It uses deterministic
local operations and calls no model provider. You will create a run, inspect its
steps, approve its gate and reopen its retained evidence.

## Prerequisites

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

## 1. Get the source and dependencies

```sh
git clone https://github.com/absmach/loom.git
cd loom
(cd examples/dashboard_host && mix deps.get)
```

All subsequent commands in this walkthrough run from the repository root.
Keep the complete checkout: the example depends on sibling SDK and engine packages.

## 2. Create a separate local database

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

## 3. Start the host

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

See [Using the dashboard](dashboard.md) for filters, controls and recovery states.
The [demo README](../examples/dashboard_host/README.md) describes additional
fixtures and opt-in host features.

## 4. Stop and reopen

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
external state. Follow [recovery guidance](operations.md#recovering-interrupted-work).
Run `preview_postgres.py status --state "$LOOM_TUTORIAL_STATE"` for database status.
`stop` stops PostgreSQL, not the host, so stop the host first.

## Next steps

- [Embedding Loom](embedding.md): a runnable, disposable SDK tutorial, then a
  checklist for a durable application integration.
- [Configuration](configuration.md): explicit storage, pool settings and host options.
- [Loom Code](coding-workflows.md): Git worktrees, agent configuration and publication.
- [Development](internal/development.md): repository layout and focused checks.
