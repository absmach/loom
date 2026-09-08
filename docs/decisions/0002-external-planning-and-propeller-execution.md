# ADR 0002: External planning and Propeller-backed execution

- Status: Accepted; implementation pending
- Date: 2026-09-08
- Supersedes: PRD v0.3 and bootstrap plan's internal planning, mandatory review/merge pipeline,
  local-first production runtime, and deferred Propeller/persistence direction

## Context

The bootstrap combines objective decomposition, scheduling and local coding-agent execution. Its planner
calls Claude and its task lifecycle assumes built-in validation, review and merge stages. This couples
reasoning to control-plane execution and makes review a separate adapter category from other worker roles.

The intended system now includes Tito, an independent Rust AI Marshal that owns reasoning, observation
and replanning. Propeller provides distributed placement, Proplets execute workloads, FluxMQ transports
messages, and Atom supplies platform identities/authorization. Proplets currently have Wasm-oriented
launch contracts and need an explicit extension to run arbitrary coding harness workloads.

## Decision

- Loom accepts versioned JSON plans over HTTP and exposes authoritative snapshots, results and replayable
  events. JSON Schemas and fixtures are established before Tito is implemented.
- Remove Loom's internal LLM planner and Markdown objective intake after preserving structural graph
  validation behind the external plan contract. Tito is developed outside this repository in `tito`. Loom acceptance uses a small deterministic JSON
  plan/command client and does not depend on Tito being implemented.
- Separate task role, harness adapter, result contract and execution backend. Review/testing/integration
  become explicit graph tasks; deterministic result validation and publication policy remain in Loom.
- Loom owns task eligibility, admission, execution attempts and semantic retry policy. Propeller owns
  compatible workload placement and infrastructure lifecycle, without executing a duplicate agent DAG.
- Extend Proplet/runtime contracts for arbitrary workloads while preserving Wasm. Implement one
  coding-harness-capable runtime and prove workspace, logs, results and cancellation before broader support.
- Use Docker Compose as the initial development/integration deployment, building on Propeller's existing
  Atom/FluxMQ base and workload stack. Add Loom and a dedicated durable PostgreSQL store.
- Require idempotent submission, graph-revision checks, stale-attempt fencing, durable events and workload
  reconciliation. Neither MQTT delivery nor OTP supervision alone guarantees durable workflow recovery.
- Keep the local runtime as an explicitly selected development/test option. It does not substitute for
  real Propeller integration acceptance or provide silent production fallback.

## Consequences

The planner and execution substrate can evolve independently of Loom. Tito can run remotely in any
runtime without joining an Erlang cluster. Coding agents need no knowledge of Loom's private OTP state.

There is cross-repository work in Propeller/Proplets, a new public contract, and a real persistence/recovery
milestone. The existing source tree is a migration starting point, not an implementation of this decision.
Historical behavior remains documented in operational guides until corresponding code changes land.

[ADR 0001](0001-terminal-ui-application.md) remains applicable to the terminal UI's application boundary.
Browser framework selection and deployment layout remain separate decisions. This ADR does not select
HTMX or Arizona and does not turn the TUI into a server.

## References

- [Current PRD](../design/prd.md)
- [Migration implementation plan](../design/implementation-plan.md)
- [Historical PRD v0.3](../design/archive/prd-v0.3.md)
- [Historical bootstrap plan](../design/archive/bootstrap-implementation-plan.md)
