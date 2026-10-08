# ADR 0005 — Extract the coding application from the generic library

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

**Status:** Superseded by [ADR 0006](../../internal/decisions/0006-native-elixir-loom-code.md); retained as extraction history
**Date:** 2026-09-17
**Supersedes:** The coding-profile/package ownership portions of ADR 0004 and slices 02–04

## Decision

Loom is a generic Erlang/OTP library. Loom Code is a separate Elixir application in
`packages/loom_code`, with its existing Erlang implementation initially retained.
It owns all coding policies, repository operations, agent adapters, MCP context,
validation/review/repair/acceptance coordination, CLI/TUI and process runtime. A
future repository move should move this package and its fixtures/tooling together.

The generic engine only runs native structured workflows. `profile: :coding` is
rejected. Its task states, scheduler, graph validation, notification projection and
record schema no longer encode coding concepts. Generic core/store builds have no
references to coding implementation modules; `scripts/check_architecture.py` enforces
this dependency direction, and isolated SDK/dashboard releases exclude the product.

## Compatibility runner and migration obligation

The current native SDK accepts read-only operations. Coding work mutates repositories
and may incur provider costs, so the existing runner cannot truthfully be registered
as a read-only operation. This extraction preserves it privately in Loom Code, using
only generic worker/job process primitives from core. Its scheduler, task lifecycle,
capacity, services and persistence implementations are application-owned compatibility
code, not another supported workflow API for new products.

This is deliberately **not a claim that the coding runner already uses the Control
API/Execution Protocol**. Atomic transitions and qualified effects/cancellation are
prerequisites. The required follow-up is to model coding stages as registered SDK
operations/gates, move the coding UI onto generic queries/events, then delete the
private runner and persistence duplication. Do not add a new coding profile or
product-specific branch back into the platform to speed up that migration.

The public native Control API, Events and Query API and SDK remain unchanged.
Clara, Synth, Lydian, Atomic and Parallax must use those generic contracts.

## Persisted data

Loom Code retains standalone record layouts and physical Mnesia table names in its
private compatibility store. Its application configuration changes from `loom` to
`loom_code`; legacy storage backend configuration has an explicit fallback.

The generic store removes coding record types/fields. Its scoped Mnesia container
layout is unchanged. A compatibility reader converts pre-extraction generic project,
task and execution tuples on read, retaining status, results, timestamps and scope.
It does not reset tables. Later writes use the smaller generic tuples. A regression
test backs up a pre-extraction fixture and verifies these projections. Downgrading
to the previous record layout after writes is not supported; retain a backup when
upgrading persistent hosts. The next storage slice will introduce schema-versioned
transactional migrations and a qualified acknowledgement boundary.

Orderly-release qualification explicitly syncs/stops Mnesia before the second boot.
This is not abrupt-VM-loss or power-loss qualification; dirty writes remain until
the atomic-storage slice.

## Validation

Run the architecture check, full Erlang suite, Loom Code and SDK Mix tests, dashboard
host tests, isolated consumer/release checks, and standalone coding packaging checks.
Keep product fixtures with the product. Live paid-agent acceptance remains explicit.
