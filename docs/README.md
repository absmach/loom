# Loom documentation

This directory is the canonical guide to the implementation currently in the repository. The
[product requirements](design/prd.md) describe the intended product, while the
[implementation plan](design/implementation-plan.md) sequences the external-planner and Propeller migration. When they
differ, the current-system guides and code describe what Loom does today.

The accepted target separates Tito (external Rust AI Marshal), Loom (durable agent control plane), and
Propeller/Proplets (workload placement and execution), using Atom and FluxMQ as platform services. See
[ADR 0002](decisions/0002-external-planning-and-propeller-execution.md). The current code accepts JSON plans without an internal planner and still uses the local runtime and
ETS store. [Expanded contracts](../contracts/README.md) have schemas and pure semantic checks; their
durable execution path remains pending. The [bootstrap record](design/archive/bootstrap-implementation-plan.md)
is retained as history.

## Choose a path

If you want to try Loom:

1. [Getting started](getting-started.md)
2. [Running Loom](operators/running-loom.md)
3. [CLI reference](operators/cli.md) or [TUI guide](operators/tui.md)
4. [Troubleshooting](operators/troubleshooting.md)

If you want to understand Loom:

1. [Core concepts](concepts.md)
2. [Architecture](architecture.md)
3. [Product requirements](design/prd.md)
4. [Architecture decisions](decisions/README.md)

If you want to change Loom:

1. [Development setup](development/setup.md)
2. [Testing](development/testing.md)
3. [Adding an adapter](development/adding-an-adapter.md)
4. [Implementation plan](design/implementation-plan.md)

## Current boundaries

- Loom is single-user and has no login or user administration.
- `loom_store_ets` is the only store backend; state does not survive a VM restart.
- Worker execution is local through OS processes. Remote/container runtimes remain future work.
- The CLI and TUI connect to the running release over distributed Erlang RPC.
- Scheduling, validation, review, and merging are disabled unless enabled in project options.
- `scripts/run_e2e.sh` tests only OpenCode-to-Ollama connectivity; it does not run a Loom project.

Documentation should describe implemented behavior in the present tense and planned behavior as future
work. Avoid copying the PRD into operational guides.
