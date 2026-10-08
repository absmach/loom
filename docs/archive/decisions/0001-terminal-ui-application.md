# ADR 0001: Keep the terminal UI as a separate umbrella application

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

- Status: Accepted
- Date: 2026-08-08

## Context

Loom needs a lightweight single-user operations interface for project/task state, worker placement,
attention items, execution output, and guarded actions. The command should remain `loom tui`, and the
first version should not introduce a browser stack, service, repository, or authentication system.

Putting the terminal loop in `loom_cli` initially minimized structure, but the UI quickly acquired its
own state/update/render core, terminal lifecycle, navigation, action confirmation, backend contract, and
test suite. Those concerns are distinct from command-line parsing and RPC transport.

## Decision

Implement the interface as the `loom_tui` OTP application inside the existing rebar3 umbrella.

- `loom_tui` owns terminal behavior, rendering, UI state, and `loom_tui_backend`.
- `loom_cli` owns the escript, parses `loom tui`, and supplies `loom_tui_rpc`.
- The escript bundles both applications and the release includes both.
- The TUI consumes public API snapshots/actions and never reads ETS or private process state.
- There is still one repository, one release, one user-facing executable, and no additional server.

## Consequences

The boundary gives TUI development and testing a clear home, prevents ordinary CLI code from becoming a
frontend bucket, and leaves room for another frontend to consume the same public API later.

It adds one small OTP application and an adapter module between the TUI-owned behaviour and the existing
RPC client. The application has no supervision tree because it runs inside the short-lived client
process.

If Loom later requires a multi-user/browser control center, that frontend should be designed separately
against the public API/event model rather than growing `loom_tui` into a server platform.
