# Architecture

> This describes the current bootstrap implementation. The accepted
> [target architecture](design/prd.md) moves planning to Tito and execution to Propeller/Proplets;
> the [implementation plan](design/implementation-plan.md) tracks that migration. Those changes are not
> implemented by updating these documents.

Loom is a rebar3 umbrella composed of seven small OTP applications. The application boundaries separate
domain control, persistence, process execution, external agents, command transport, and terminal
presentation without turning them into separate services.

## Request and execution flow

```text
loom CLI / loom TUI
        |
        | distributed Erlang RPC
        v
     loom_api
        |
        v
     JSON admission -> per-project supervision tree
                    |
                    v
          Scheduler -> Worker adapter -> Runtime -> OS process
                    |                         |
                    +-> Validation            +-> OpenCode / Claude
                    +-> Review
                    +-> Merge
```

The CLI and TUI are clients of `loom_api`. They do not query ETS or inspect private OTP process state.
The API combines stored records with live coordinator status into presentation-neutral maps.

## OTP applications

| Application | Responsibility | Direct Loom dependencies |
| --- | --- | --- |
| `loom_store` | Store facade, backend behaviour, ETS implementation, records | none |
| `loom_core` | Tasks, projects, scheduling, capacity, Git, validation, review, merge, notifications | `loom_store` |
| `loom_runtime` | Runtime facade and local OS-process backend | none |
| `loom_adapters` | Worker, review, and notification behaviours and implementations | `loom_runtime`, `loom_store` |
| `loom` | Top-level application, supervision, and public API | store, core, runtime, adapters |
| `loom_tui` | Terminal state/update/render loop and TUI backend contract | none |
| `loom_cli` | Escript entrypoint and distributed Erlang RPC adapters | `loom_tui` |

Some runtime calls cross these compile-time boundaries through behaviours or configured modules. This is
intentional: core orchestration depends on contracts, while concrete adapters are selected in options.

## Supervision

```text
loom_sup (one_for_one)
├── loom_capacity_manager
├── loom_notification_service
├── loom_project_sup_sup (dynamic one_for_one)
│   └── loom_project_sup (one_for_all, one per project)
│       ├── loom_task_sup
│       │   └── loom_task (one per task)
│       ├── loom_repo_manager
│       ├── loom_worker_sup
│       │   └── loom_worker (temporary, one per execution)
│       ├── loom_project_coordinator
│       ├── loom_scheduler
│       ├── loom_review_coordinator
│       └── loom_merge_coordinator
├── loom_plan_admission
└── loom_http (optional loopback listener)
```

Global services use `one_for_one`: one failing service can restart independently. Each project uses
`one_for_all` because its coordinators maintain related in-memory views and must rebuild together.
Worker children are temporary; the scheduler monitors them, records unexpected exits, releases capacity,
and transitions the associated task.

## Public API and transport

The internal planner has been removed. `loom_plan` decodes the experimental JSON contract,
`loom_graph` validates its DAG, and `loom_plan_admission` serializes acceptance and replay checks.
An optional Cowboy listener exposes `POST /v1/jobs`, `GET /v1/jobs` and `GET /v1/jobs/:id` on loopback.
These endpoints currently return legacy project/run IDs. They do not yet implement authenticated remote
admission, durable job storage, plan revisions or Propeller execution.


`loom_api` exposes submission, project/task queries, overview snapshots, approval, cancellation, and
escalation resolution. The CLI's `loom_cli_rpc` invokes that module on the configured release node.

`loom_tui` defines its own smaller `loom_tui_backend` behaviour. The `loom_cli` application supplies
`loom_tui_rpc`, which delegates to the existing RPC transport. As a result, the terminal UI can be tested
with an in-process backend and does not depend on CLI implementation details.

RPC uses a 30-second timeout for ordinary reads and infinity for submission and operator actions. Node
name and cookie are configurable through `LOOM_NODE` and `LOOM_COOKIE`.

## Storage and state

`loom_store` is a facade over a configured `loom_store_backend`. The current `loom_store_ets` backend
stores projects, tasks, executions, reviews, merges, notifications, and events in ETS.

Records and events are the durable-data model, but the current backend is not durable. Restarting the VM
loses all state, and the top-level application does not reconstruct project supervisors after restart.
PostgreSQL and crash recovery remain deferred work.

Events capture audit/history facts. Live process state—such as queued capacity references and pending
merge candidates—stays in the responsible process. API snapshots deliberately combine the two.

## Execution isolation

When repository options are present, `loom_repo_manager` creates one Git worktree per task. The scheduler
constructs a bounded task package and starts a `loom_worker`; the worker calls the configured adapter;
the adapter delegates command execution to `loom_runtime`.

`loom_runtime_local` uses `open_port` with an executable plus argument list, optional working directory,
environment, timeout, and output callback. It records wall-clock and monotonic timing, node, and OS PID.
Cancellation terminates the worker process, cleans capacity state, and persists task/execution audit data.

## Presentation boundary

`loom_tui` is a separate OTP application but not a server and not a separate repository. `loom tui`
starts it inside the short-lived escript process. It refreshes snapshots through the same public API used
by other clients. This keeps a future browser or multi-user UI possible without allowing today's TUI to
become an alternate control plane.

## Security model

There is no application authentication or authorization. Operator identity is metadata sourced from
`LOOM_APPROVED_BY` or `USER`. Distributed Erlang cookies provide node authentication and should be
treated as secrets; the current setup is suitable only for a trusted local environment.

See [ADR 0001](decisions/0001-terminal-ui-application.md) for the TUI application boundary.
