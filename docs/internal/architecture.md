# Architecture

This guide describes the current standalone implementation. The accepted target
is the [Loom product architecture](design/loom-product.md), recorded in
[ADR 0004](decisions/0004-embedded-engine-and-public-interfaces.md). The embedded
engine now runs structured read-only workflows through native facades and an
[Elixir SDK](../../packages/loom_elixir/README.md). Dashboard and durable effect
qualification remain pending.

Loom is a rebar3 umbrella composed of seven small OTP applications. The application boundaries separate
domain control, persistence, process execution, external agents, command transport, and terminal
presentation without turning them into separate services.

The built-in planner and local process runtime form the standalone product. `loom_planner` performs
initial decomposition through its configured adapter, supplies committed repository context, delegates
DAG checks to `loom_graph`, and starts the per-project tree. Optional Claude planning MCP sessions inspect
source and tests at the captured revision. `loom_repair_coordinator` handles opt-in
failure-driven repair, while `loom_project_coordinator` owns follow-up graph updates.
`loom_acceptance_coordinator` assesses the integrated objective after the graph finishes;
the project coordinator applies its decision and preserves the completion gate. The
[implementation checklist](design/implementation-plan.md) tracks current work.

## Request and execution flow

```text
loom CLI / loom TUI
        |
        | distributed Erlang RPC
        v
     loom_api
        |
        v
     Planner -> per-project supervision tree
                    |
                    v
          Scheduler -> Worker adapter -> Runtime -> OS process
                    |                         |
                    +-> Validation            +-> Coding CLI (five adapters)
                    +-> Review
                    +-> Merge
```

The CLI and TUI are clients of `loom_api`. They do not query ETS or inspect private OTP process state.
The API combines stored records with live coordinator status into presentation-neutral maps.


Embedded hosts use `loom_control:submit/3`, `decide_gate/3` and `cancel/3`, with
`loom_query:get/3`, `list/3` and `events/3`. Every call carries a host-built scope and
actor context. An immutable operation registry chooses trusted modules; a host
policy checks current authority. `loom_operation` runs registered read-only work
in core-owned supervised workers. A native gate waits for a bound host decision.
See [native API contracts](design/embedded-contracts-v1.md#implemented-native-apis)
for fields, errors, projection limits and the temporary halt-on-restart semantics.

## OTP applications

| Application | Responsibility | Direct Loom dependencies |
| --- | --- | --- |
| `loom_store` | Store facade, Mnesia durability, ephemeral ETS, records | none |
| `loom_core` | Tasks, projects, scheduling, capacity, Git, validation, review, merge, notifications, scoped context | `loom_store` |
| `loom_runtime` | Runtime facade and local OS-process backend | none |
| `loom_adapters` | Planner, worker, review, notification and opt-in MCP launch integration | `loom_runtime`, `loom_store`, `loom_core` |
| `loom` | Top-level application, supervision, and public API | store, core, runtime, adapters |
| `loom_tui` | Terminal state/update/render loop and TUI backend contract | none |
| `loom_cli` | Escript entrypoint and distributed Erlang RPC adapters | `loom_tui` |

Some runtime calls cross these compile-time boundaries through behaviours or configured modules. This is
intentional: core orchestration depends on contracts, while concrete adapters are selected in options.

## Embedded build boundary

`packages/loom_elixir` is a Mix project depending on the independent Mix entry point
in `apps/loom_core`, which depends on `apps/loom_store`. The same Erlang sources
still build in the standalone Rebar umbrella. Engine consumers do not load the root
Rebar config or compile `loom_runtime`'s C helper. Generic worker and log notification
modules belong to core. Coding helper modules remain in core during extraction,
but the embedded profile never starts coding services or resolves their adapters.

Store metadata includes Mnesia for packaging without automatically starting it;
the host configures its directory/node and uses load mode in releases. `Loom.Instance`
wraps native supervision directly, including optional OTP registration. `Loom`
client functions call the native APIs. `Loom.Subscription` performs bounded,
authorized cursor reads and acknowledges pages; it owns no workflow scheduling.
The [embedded host](../../examples/embedded_host) is the runnable consumer fixture.

## Supervision

The tree below is the standalone composition. Embedded hosts can now supervise
`loom_instance` children, each with context, capacity, notification, dynamic
project supervision and scoped recovery. Each instance uses `one_for_all` and
owns its service lookup table; one instance's restart does not stop another.
The same coordinator, scheduler and task lifecycle serve both profiles. The default
embedded project tree starts only task/worker/job supervisors, coordinator and
scheduler; coding adds the repository, review, merge, question, repair and acceptance
services shown below. See [instance lifecycle](design/embedded-contracts-v1.md#implemented-instance-lifecycle).

```text
loom_sup (one_for_one)
├── loom_context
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
│       ├── loom_merge_coordinator
│       ├── loom_question_coordinator
│       ├── loom_repair_coordinator
│       └── loom_acceptance_coordinator
└── loom_planner
```

Global services use `one_for_one`: one failing service can restart independently. Each project uses
`one_for_all` because its coordinators maintain related in-memory views and must rebuild together.
Worker children are temporary; the scheduler monitors them, records unexpected exits, releases capacity,
and transitions the associated task.
Every project preserves stored history after a same-node restart, without
replaying task startup from the original submission. A restarted, still-open
project — acceptance-enabled or not — now resumes each stored task
individually rather than halting outright: `loom_task_reconciliation:reconcile/1`
resumes every task verbatim at its own persisted status — safe because only
a `running` task was ever free to mutate its git worktree — except a
`running` task, which it resumes as `ready` if the worktree is clean (no
commits since `base_commit`, no uncommitted diff) or escalates to
`escalated_for_human_review` otherwise (including a missing worktree or a
failed git call — fail closed, not open). Escalated and safely-resumed tasks
both restart through `loom_task`'s `{resume, Task}` path, which enters the
task directly at that status instead of forcing it back through `created` ->
`waiting_dependencies` like a fresh submission; gen_statem's `state_enter`
re-persists and re-notifies exactly as a fresh transition would, so the
scheduler/review/repair/question/acceptance coordinators need no changes of
their own — they already react to a task's current status, not how it got
there. The project's own stored status (`active`, `evaluating`, or
`escalated_for_human_review`) is left exactly as found rather than forced,
so an in-flight objective-acceptance round resumes too: an assessor is
read-only until its result is applied through the single, round-checked
`acceptance_result/3` step, so a round interrupted mid-assessment left
nothing uncertain to reconcile beyond the per-task handling above — the lost
job's cost is wasted, nothing else is unsafe. `loom_acceptance_coordinator`'s
own `start_next/1`, unmodified, already redispatches any project it finds
`evaluating` — the same check it runs after every ordinary status change, not
a restart-specific one — so the restarted round is picked up with no
acceptance-specific restart code. Completed and genuinely failed projects
retain their terminal status untouched.

Reconciliation itself failing (a store error, a corrupt record — not any
individual task or round being unsafe) is the one remaining halt path: the
project is marked `failed`, with the interruption reason and a history entry
on its acceptance map (`project_restart_interrupted` /
`project_restart_requires_reconciliation`), tasks left exactly as they were
with no processes recreated — preserved evidence over a half-built,
possibly-stuck `active` project. This still doesn't reconcile live OS
processes or restore a workflow after node shutdown by itself — see
[Storage and state](#storage-and-state) for how a durable backend plus
boot-time reconstruction extends the same guard across a full restart, not
only a same-node one.

`loom_merge_coordinator` and `loom_project_coordinator` likewise reconstruct
merge outcomes from the durable `merges` records on every restart, rather
than leaving them at their in-memory default. Without this, a restart's
generic "which completed tasks need processing" check has no memory of which
were already integrated: it would re-merge an already-merged task (a real git
backend treats this as a safe no-op, but Loom would still write a duplicate
`#merge{}` record and, for a supervised project, re-prompt the operator to
approve a merge that already happened) and reset the `integrated` dependency
gate (`dependency_gate => integrated`, set automatically whenever
`merge_enabled` is true — not a rare opt-in), permanently stranding a
dependent of an already-merged task. `loom_merge_coordinator:reconcile_merge_state/2`
seeds `merged`/`failed` from every stored `#merge{}` for the project (a
completed record always wins over any failed attempts for the same task);
`loom_project_coordinator:reconcile_integrated/1` seeds `integrated` the same
way. Neither changes the merge or dependency logic itself — both only affect
what a restart assumes it already knows.

`loom_capacity_manager` is a top-level service (see the tree above), outside
every project's `one_for_all` subtree, so a same-node project restart never
touches it. A full node restart does, and its `costs` map (spend reported
against `global_budget`/`project_budgets`) had no durable backing, so a
restart would silently reset every project's spend to 0. `report_cost/2` now
also appends a `#cost_ledger_entry{}` to the durable `cost_ledger` table, and
`init/1` reconstructs `costs` by summing that ledger per project — for a
fresh store the ledger is empty and this is `#{}`, same as before. The
budget limits themselves (`global_budget`, `project_budgets`) remain static
sysconfig, re-supplied identically on every boot; only the *spent* amount
needed reconstructing.

## Public API and transport

`loom_api` exposes submission, project/task queries, overview snapshots, approval, cancellation, and
escalation resolution. The CLI's `loom_cli_rpc` invokes that module on the configured release node.

`loom_tui` defines its own smaller `loom_tui_backend` behaviour. The `loom_cli` application supplies
`loom_tui_rpc`, which delegates to the existing RPC transport. As a result, the terminal UI can be tested
with an in-process backend and does not depend on CLI implementation details.

RPC uses a 30-second timeout for ordinary reads and infinity for submission and operator actions. Node
name and cookie are configurable through `LOOM_NODE` and `LOOM_COOKIE`.

## Storage and state

The standalone store remains described below. The embedded foundation additionally
supports explicit Mnesia or ephemeral ETS handles across context, capacity,
notifications and workflow services. Fixed Mnesia tables isolate record keys,
namespace indexes and counters. Instance supervisors own ephemeral ETS tables.
Opening a handle preserves standalone tables and host configuration. Library
application startup leaves storage initialization to the selected composition
root. These are individual store operations; atomic transitions remain pending. See [native v1 contracts](design/embedded-contracts-v1.md)
for the implemented boundary and its limits.

`loom_store` is a facade over a configured `loom_store_backend`. The default `loom_store_ets` backend
stores projects, tasks, executions, reviews, merges, intakes, context items, notifications,
cost ledger entries, and events in ETS; it is not durable, and restarting the VM loses all state.

`loom_store_mnesia` is an opt-in alternative backend implementing the same contract with Mnesia
`disc_copies` tables, so data survives a VM restart — set `{loom_store, [{backend, loom_store_mnesia}]}`
(see [Configuration](../configuration.md#durable-storage)). Each entity keeps its own table, matching
the ETS backend's one-record-type-per-table convention; a dedicated durable counter table backs
`next_id/1` and `next_event_id/0` so identifiers and event ordering also survive a restart (the ETS
backend's `erlang:unique_integer/1`-based counters do not — they reset every run, which is fine for an
ephemeral store but would corrupt event ordering and risk key collisions in a durable one).

`loom_app:start/2` pairs the durable backend with reconstruction: after `loom_sup` comes up (with an
empty `loom_project_sup_sup`, as always), it calls `loom_project_sup_sup:reconcile_from_store/1`, which
starts a supervisor for every stored project `loom_project_coordinator:needs_restart_reconciliation/1`
identifies as still needing one — any non-terminal project, plus a `failed` project specifically left
`interrupted` by an unresolved earlier restart (so an operator can still reach it, potentially across
several more restarts, not only the one immediately following the interruption). A project that is
genuinely `completed` or `failed` for an ordinary reason gets no supervisor; status and history reads
already work directly against the store without one, and reconstructing the whole history would grow
unboundedly for no benefit. Each reconstruction runs through the exact same `initialize_project/4` restart
guard (see [Supervision](#supervision)) a same-node one_for_all restart already goes through — resuming
safe tasks, escalating uncertain ones, falling back to the older halt-and-preserve outcome only if
reconciliation itself fails — so a full node restart and a live one_for_all restart converge on identical
behavior. A per-project reconciliation failure at the *supervisor-startup* level (as opposed to a single
task's own reconciliation, handled inside `initialize_project/4`) is recorded as a
`project_reconciliation_failed` event rather than aborting the others or crashing boot.

This still isn't full restart safety: task-level reconciliation only looks at git worktree evidence, not
whether an OS-level worker process is still alive post-restart (a live one_for_all restart already
guarantees it's dead by the time anything reacts — `loom_job_sup` and the capacity-reconciliation work
cover that — and a full node restart kills everything by definition). It also can't reconcile an
in-flight objective-acceptance round, which keeps the older halt-and-preserve treatment.

Events capture audit/history facts. Live process state—such as queued capacity references and pending
merge candidates—stays in the responsible process. API snapshots deliberately combine the two.

## Execution isolation

When repository options are present, `loom_repo_manager` creates one Git worktree per task. The scheduler
constructs a bounded task package and starts a `loom_worker`; the worker calls the configured adapter;
the adapter delegates command execution to `loom_runtime`.

`loom_runtime_local` opens the packaged Linux `loom_process_guard` executable with
an argument list, optional working directory, environment, timeout, and output
limit. The small native helper is part of the standalone release, with no service
or third-party library dependency. It uses Linux
[child subreaping](https://man7.org/linux/man-pages/man2/PR_SET_CHILD_SUBREAPER.2const.html)
and repeatedly kills/reaps direct and newly adopted children, including detached
sessions, before reporting completion. Control-pipe closure triggers the same
cleanup independently of the BEAM process. Normal supervisor shutdown requests
cleanup and waits; an untrappable kill or VM crash starts asynchronous cleanup.

The protocol uses bounded packet-4 frames and acknowledges each output chunk.
Frames fit within Linux `PIPE_BUF`, avoiding partial frames when a deadline expires.
The helper's deadline remains active while output is backpressured. A hard output
limit (default 1 MiB, configurable up to 16 MiB) fails the execution instead of
allowing truncated structured results to pass. Results carry captured byte counts,
truncation state, timestamps, node, and the command's OS PID. Commands receive EOF
on stdin; `PWD` follows the supplied working directory. Stored execution output
still keeps a 256 KiB tail; the bounded captured prefix remains in result metadata.

This is process lifecycle supervision, not a security sandbox. A worker's death does
not by itself prove its OS process tree is gone: an untrappable kill (VM crash, or a
supervisor shutdown escalating past its timeout) leaves the guard's cleanup running
independently. `loom_scheduler` keeps a forced-death task's capacity slot reserved —
uninterruptible kernel tasks included — until the guard's own OS pid is confirmed
gone, or a bounded `capacity_reconcile_timeout_ms` elapses and the release proceeds
with a logged `capacity_reconcile_timeout` event. This holds within a running
project; durable ownership/reconciliation across a node restart remains part of
Phase 4.

Validation and review jobs run as supervised children of `loom_job_sup`, a sibling
in the project tree, rather than bare unlinked `spawn_monitor` processes. A
coordinator-crash-triggered one_for_all restart now tears an in-flight job down
along with everything else instead of orphaning it to finish into a dead mailbox.
`loom_scheduler`'s and `loom_review_coordinator`'s bootstrap handlers also replay
`validating`/`reviewing` task status, the same way `ready` is replayed, so a task
discovered mid-validation or mid-review after a restart resumes rather than
waiting forever for a transition that already happened. This closes a genuine
race, not a hypothetical one: a resumed task's `state_enter` fires its
`{task_status, ...}` notification as soon as `loom_project_coordinator` starts
it, which can race that coordinator's own siblings still subscribing during
their own bootstrap — the replay is what catches a task the initial fan-out
reached no subscriber for.

The five worker adapters support OpenCode, Claude Code, Codex, Antigravity CLI and Mistral Vibe. They
share launch/result handling while retaining provider-specific flags and permissions. Optional Ollama
planner/reviewer adapters call structured HTTP generation without a tool loop. See
[Adapter contracts](adapters.md) for launch and result handling, and
[Validation history](validation.md) for live evidence.

## MCP communication boundary

`loom mcp` is an MCP 2025-11-25 stdio bridge that calls `loom_api` over the existing Erlang RPC transport.
The supervised `loom_context` service validates separate planning and execution scopes. Planning uses
bounded immutable Git reads in `loom_repository_context`; workers store findings/requests through
`loom_store`. Claude planning and OpenCode/Claude workers opt into per-process connection configuration. The Ollama
inference endpoint and test snapshot observer remain separate mechanisms.

The coding client owns the bridge's bidirectional stdio connection; the one-shot worker runtime is
unchanged. Capabilities expire, are revoked after execution and disappear on service restart. Blocking
requests hold successful task results in `waiting_for_context` before validation, release execution
capacity and resume through a new execution after an operator or bounded question-planner answer. Context records remain ephemeral
with ETS. Planning evidence is stored on the project and in its `plan_validated` event; the public API
exposes it as `planning_context`. Repair inspection evidence is retained in task repair
history. There is no HTTP MCP listener. The [MCP design](design/mcp.md) details the
contracts and trust boundary.

## Automatic repair and graph ownership

When enabled, execution, validation, and review failures enter `waiting_for_repair`
under the task's existing attempt limit. `loom_repair_coordinator` runs one job per
project with shared capacity/budget admission, a queue-and-generation deadline,
and a project-wide planning allowance. Its `replan/2` adapter call receives bounded
recent histories, shared context, the objective, the current graph, and committed
repository evidence from the failed worktree's HEAD. A changed HEAD invalidates the
response. Missing evidence, invalid responses, and exhausted limits escalate.

`loom_repair` validates the response and builds a combined DAG. The project
coordinator serializes installation: the original task receives repair instructions,
new follow-up tasks get locally allocated IDs, and unstarted consumers are redirected
to wait for the follow-up leaves. Original criteria, worktree, histories, and policy
survive. Running/completed consumers cannot be rewritten; new prerequisites for the
failed task and arbitrary graph replacement are unsupported. Readiness is evaluated
after task processes and dependency maps are installed.

The coordinator publishes graph updates to subscribers. The merge coordinator
refreshes its expected tasks and dependencies, and project completion checks the
current graph so a stale merge snapshot cannot omit added work. Each new task uses
the usual validation, review, and merge approval path. Task state and repair-history
version checks reject cancelled or stale results. History and `repair_plan_applied`
events retain instructions, evidence, added IDs, and dependency changes.

These guarantees apply within the running project. Without objective acceptance
enabled, supervisor restarts still rebuild from the original startup arguments.
Acceptance-enabled projects instead preserve stored evidence and stop unfinished
work for reconciliation, as described under [Supervision](#supervision). Neither
path provides durable recovery or reconstruction of revised graphs.

## Objective acceptance ownership

When configured, every project completion path enters `evaluating` only after the
current graph integrates. `loom_acceptance_coordinator` reserves shared capacity,
captures the target revision, and invokes `assess/2` with the original objective,
operator answers, recent task evidence, and annotated shared findings. Its deadline
covers queueing and generation; cancellation and stale rounds discard late results.
Repository changes invalidate the result, and reported cost enters shared accounting.

`loom_acceptance` checks a closed response shape, exact criterion coverage, evidence
IDs, and a valid follow-up DAG. These checks cannot decide semantic adequacy of
evidence. The project coordinator serializes accepted, follow-up, and escalated
decisions with separate per-project round and added-task limits. It stores criterion
reports, revision and inspection evidence, reasons, and generated IDs in acceptance
history. Roots depend on all previous work; descendants start after predecessor
integration. All added work retains ordinary task gates and project autonomy.

Only accepted assessments publish objective completion. The API exposes status,
history, and round-specific retry/abandon actions; abandonment also stops an active
assessment. Recovery across supervisor or node restarts remains Phase 4 work.

## Presentation boundary

`loom_tui` is a separate OTP application but not a server and not a separate repository. `loom tui`
starts it inside the short-lived escript process. It refreshes snapshots through the same public API used
by other clients. This keeps a future browser or multi-user UI possible without allowing today's TUI to
become an alternate control plane.

## Security model

There are no authenticated operator accounts or per-user access rules. Operator identity is metadata sourced from
`LOOM_APPROVED_BY` or `USER`. Distributed Erlang cookies provide node authentication and should be
treated as secrets; the current setup is suitable only for a trusted local environment.

See [ADR 0001](decisions/0001-terminal-ui-application.md) for the TUI application boundary.
