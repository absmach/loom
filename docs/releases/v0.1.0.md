# Loom v0.1.0 — 8 October 2026

The first tagged Loom platform release provides workflow coordination for
applications that supply their own agents, operations and policies. Applications
can embed the engine or use the shared service with independent workers. Jarvis
will be developed separately; Atomic production migration is deferred.

## Included

- PostgreSQL workflow state, command replay, authorization, dependencies, approvals,
  bounded loops, named signals, child workflows and conservative effect recovery.
- Elixir SDK, authenticated HTTP service, independent client/worker runtime,
  worker discovery, accounting budgets and optional OpenTelemetry propagation.
- CLI/MCP authoring tools, schemas, validation, deterministic fixtures, immutable
  workflow versions, reviewed artifact promotion and deployment diagnostics.
- Phoenix dashboard, local Docker Compose stack and deterministic sample worker.
- IANA timezone cron scheduling, retained timezone rules and explicit DST behavior.
- Opt-in active/standby coordinator failover with PostgreSQL ownership fencing.
- Verified archives, retention, controlled restore, drain and credential rotation.
- Airlock worker/gateway adapter and the existing Loom Code application.

The engine remains generic. An application's lead-agent prompts, task planning,
code review and merge rules belong in that application.

## Install

Check out the tagged repository using credentials with access to it:

```sh
git clone --branch v0.1.0 https://github.com/absmach/loom.git
cd loom
python3 scripts/compose.py up
```

The local stack needs Docker Engine with Compose v2, Python 3 and OpenSSL. It
builds its own Erlang/Elixir releases and needs no model account or sibling
repository. Open `http://localhost:4116/loom`; the authenticated API listens on
loopback port 4117. See [the Compose guide](../getting-started.md).

For an embedded Elixir application:

```elixir
{:loom_elixir,
 git: "https://github.com/absmach/loom.git",
 tag: "v0.1.0",
 subdir: "packages/loom_elixir"}
```

Commit the application's `mix.lock`. Keep the full fetched checkout: sibling Loom
packages and native applications are part of the dependency tree. Separate Hex
packages and public container images are not published by this release. The
[SDK guide](../../packages/loom_elixir/README.md),
[service example](../../examples/service_host/README.md) and
[Airlock adapter](../../packages/loom_airlock/README.md) describe the other entry
points. The Airlock adapter additionally needs a compatible Airlock checkout;
`LOOM_AIRLOCK_PATH` selects it.

Qualification uses Elixir 1.20.2, OTP 29 and PostgreSQL 18.6. The declared minimum
is Elixir 1.17 / OTP 27; a minimum-version test matrix has not been run. PostgreSQL
configuration currently requires major 18, a writable primary and direct sessions.

## Upgrade and recovery

This release uses PostgreSQL schema **15**. Before upgrading an existing checkout,
stop all coordinators and back up the database together with credentials, receipt
authority and worker journals. Build from the tag, run the explicit migration,
then start the new release. Runtime startup does not migrate automatically.

For the local stack, follow [Compose upgrades](../getting-started.md). Preserve
`.local/compose` and the database volume; do not regenerate credentials against
retained data. Existing UTC schedules keep their behavior. New timezone schedules
retain their reviewed rule snapshots; see [scheduling](../scheduling.md).

Binaries supporting only earlier schemas reject schema 15. Rollback requires the matching pre-upgrade backup
and the normal external-effect reconciliation; changing a Git checkout alone does
not undo a database migration. Use [service operations](../service-operations.md),
[storage recovery](../storage-lifecycle.md) and [HA operations](../high-availability.md).

## Qualification and limits

The release evidence is retained in the
[v0.1.0 qualification record](../internal/qualification/v0.1.0/README.md).
The earlier feature records cover
[authoring](../archive/design/authoring-batch1.md),
[timezone scheduling](../archive/design/timezone-batch2.md),
[coordinator HA](../archive/design/ha-scale-batch3.md) and
[Atomic contract compatibility](../internal/qualification/batch4/README.md).
Each record identifies its actual tested source and scope.

- Authoring is deterministically qualified. Independent Codex CLI/Claude Code
  model trials are unrun; no measured autonomous coding or authoring success rate
  is claimed.
- Live provider cleanup, cancellation and actual usage/cost reconciliation require
  acceptance in the chosen environment. Synthetic agent/provider fixtures do not
  establish those guarantees. Atomic rollout and legacy retirement have not occurred.
- HA qualification covers two processes on one machine and one PostgreSQL primary,
  nine failure/recovery scenarios and a ten-minute load run. It does not establish
  separate-host redundancy, PostgreSQL promotion, a multi-day soak or arbitrary scale.
- The local Compose dashboard uses demo authentication and loopback bindings. A
  public deployment must supply its own host authentication and scoped credentials.
- Unknown external effects stay unresolved until evidence supports recovery.
  Coordinator restart does not make arbitrary external work safe to repeat.

These limits are recorded follow-up work. They do not prevent applications from
using this tagged platform through its public interfaces within the tested profiles.
