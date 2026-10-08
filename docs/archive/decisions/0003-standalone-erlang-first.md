# ADR 0003: Build standalone Loom first

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

**Status:** Superseded in part by [ADR 0004](../../internal/decisions/0004-embedded-engine-and-public-interfaces.md)
for the application boundary; standalone coding behavior remains supported.
**Date:** 2026-09-09
**Supersedes:** ADR 0002's external-planner and distributed-execution migration, withdrawn from the active docs.

## Context

The migration introduced external service boundaries and contract work before Loom's original local
objective-to-merge workflow had passed live acceptance. The user explicitly withdrew that direction and
requested a return to the original Erlang implementation. The withdrawn proposal remains in Git history
at commit `18110a3`; it is not a deployment requirement or future destination.

## Decision

Restore Loom as one standalone application: built-in Erlang planner, local process execution, scheduler,
validation, review, merge coordination, state and CLI/TUI operations. Restore Markdown objective intake
and the existing configurable planner adapter. Retain the extracted structural graph validator as a
shared internal helper.

Remove migration-only external admission, contract schemas/fixtures, revision-preview machinery and
HTTP dependencies. Complete the local workflow, then implement bounded replanning within Loom and
reliable persistence/recovery. Update the visible progress checklist as work is verified.

## Consequences

- At the time of this decision, the planner performed one initial decomposition; bounded replanning was subsequent work.
- Local workers run as host processes; Git worktrees do not provide a security sandbox.
- ETS remains ephemeral until durability is implemented and verified.
- Existing internal behaviours remain, without introducing a new plugin or external-service framework.
- Sandboxing or more execution machines can be considered when requirements justify them; neither is a
  prerequisite for the standalone product.

## Implementation update — 2026-09-10

Bounded automatic repair and follow-up graph updates are now implemented within
Loom, consistent with this decision. Independent objective acceptance and durable
recovery remain pending; see the [current plan](../design/implementation-plan.md).

## Implementation update — 2026-09-11

Independent objective acceptance and conservative finding-applicability checks are
implemented. Phase 3 passed deterministic tests and both controlled live feedback
fixtures; [Validation history](../validation.md#phase-3-completion--september-11-2026)
records the evidence and its limits. Durable state, restart reconciliation, and
general process cleanup remain [Phase 4](../design/implementation-plan.md#phase-4-reliability-and-recovery).

## Phase 4 runtime update — 2026-09-11

Local process cleanup and output bounds are implemented using a small native Linux
helper packaged with the runtime application. Scheduling and workflow decisions
remain in Erlang; no external service is introduced. Building now requires a C
compiler, and the local execution backend requires Linux with `/proc`. Durable
state, crash-time capacity reconciliation, and restart recovery remain pending.
