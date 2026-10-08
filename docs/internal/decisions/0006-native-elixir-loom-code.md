# ADR 0006 — Loom Code consumes the public SDK in Elixir

**Status:** Accepted; implemented
**Date:** 2026-09-17
**Supersedes:** ADR 0005's temporary mixed-language compatibility runner


> Status update, 8 October 2026: The bounded Loom Code package consumes the public SDK. See [Coding workflows](../../coding-workflows.md).
> The original decision context and acceptance criteria below are retained as history.

## Decision

Keep the generic engine and storage in Erlang. Implement Loom Code in Elixir,
using only `Loom`, `Loom.Workflow`, `Loom.Operation` and `Loom.Authorization`.
Remove the private Erlang scheduler, workflow state, records, capacity manager,
store and legacy transports. Keep the Linux C helper for process-tree cleanup.
The root Rebar build contains only `loom_core` and `loom_store`; the product builds
with Mix. A future repository split changes dependency packaging, not ownership.

Coding is a fixed native graph: workspace, plan, bounded code/validate/review
rounds, candidate, approval, publication. Agent-specific behavior implements an
Elixir callback. The product policy admits only this canonical graph, so the
approval gate cannot be omitted through the lower-level SDK. A candidate commit
binds the reviewed tree, and publication creates a new branch with Git's atomic
create-only ref update. It does not merge into a host's active branch.

## Minimum effect support and its limits

The native registry admits all four existing protocol effect classes. Before
starting a worker, it persists the exact envelope in the execution record and
flushes the Mnesia log. Task output and command/event writes also have log barriers.
Effect completion presents the result to host authorization for receipt checking.
Loom Code signs the envelope and result; the host still owns authorization and
human approval receipts. Invalid results, callback exceptions, expired/revoked
completion and interruption produce uncertainty. Uncertainty takes precedence over
a requested cancel/failure when deriving the workflow's final status.

This deliberately uses a conservative subset of the broader effect protocol:
there is one attempt, no automatic replay, and recovery suspends unfinished runs.
That permits local coding operations without misclassifying them as read-only or
retaining a second engine. It **does not complete slices 06–09**: writes remain
split rather than transactional, queries are projections across records, there is
no automatic reconciliation/resume, cost settlement or remote cancellation proof,
and distributed fencing remains pending. A killed local VM test verifies that an
acknowledged attempt survives and is not invoked again. Power loss and cluster
failover are not qualified.

## Compatibility and product scope

This is a breaking pre-release application replacement. Old standalone tables are
not deleted and are not resumed. Legacy CLI/TUI/MCP, dynamically expanded planning,
interactive clarification and post-merge acceptance are retired with the old
runner. New interfaces must use the SDK and generic query/event contracts; those
product features require native protocol support or separate SDK adapters.
The current application delivers a complete bounded objective-to-reviewed-branch
workflow, including repair and exact-candidate approval.

See the [Loom Code guide](../../../packages/loom_code/README.md) for configuration,
operational semantics, migration and validation commands.
