# Architecture

Loom is a generic Erlang/OTP orchestration library. Elixir products embed it through
a public SDK; product behavior lives in registered operations and host policies.

```mermaid
flowchart TD
    A[Phoenix · SDK · CLI · HTTP · MCP · Webhooks] --> B[Control API]
    B --> C[Loom engine · Erlang · Mnesia]
    C <-->|Execution protocol| D[Agents · Compilers · Browsers · Services]
    C --> E[Events and Query API]
    E --> F[Dashboards · LiveView · Notifications]
```

The API/transport boxes describe extension boundaries. The implemented public
interfaces are the embedded Erlang facades and Elixir SDK; standalone remote
HTTP/MCP/CLI transports can be independent consumers.

## Ownership

| Package | Owns |
| --- | --- |
| `apps/loom_core` | Workflow DAGs, native tasks, scheduling, capacity, host authorization, gates, scoped reads and events |
| `apps/loom_store` | Generic records, instance namespaces, Mnesia persistence and ephemeral ETS |
| `packages/loom_elixir` | Elixir supervision, builders, commands, queries and subscriptions |
| `packages/loom_dashboard` | Optional Phoenix LiveView explorer using the SDK |
| `packages/loom_code` | Elixir Git/agent/validation/review operations and coding policy, using the SDK |

Clara, Synth, Lydian, Atomic and Parallax follow the same pattern as Loom Code:
supervise an instance, register operations, supply authorization and submit graphs.
They do not need Loom Code. Neither the SDK nor dashboard depends on it.

## Execution and durability

A host configures binary operation name/version pairs with trusted modules,
options and effect classes. Submitted input cannot select arbitrary modules.
Each workflow has one coordinator and native supervised task/worker processes.
The engine binds operations to instance, scope, workflow, task, attempt, input
digest and deadline; dependencies carry bounded JSON outputs. Approval binds a
specific candidate and evidence to the current workflow revision.

The accepted target is PostgreSQL as the sole durable store under
[ADR 0011](decisions/0011-postgresql-single-durable-store.md); the
[transition plan](design/postgresql-transition.md) is pending implementation.
The current runtime described below has not yet changed.

Mnesia is the durable store; [ADR 0007](decisions/0007-mnesia-storage-and-growth-boundaries.md)
records the choice, PostgreSQL tradeoffs and conditions for reconsideration. The
current `disc_copies` tables reside in RAM and on disk. Retained history/runtime
growth, broader failover and cross-database host transactions require explicit
design; the qualified profile is one active owner per instance on a local node.

The engine flushes effect intentions before invoking
workers. Interrupted effects and unfinished workflows after restart suspend for
inspection; they are never blindly replayed. State, events, intents and command
receipts commit atomically. Explicit inspection, durable budgets and
[continuation after verified success](design/workflow-continuation.md) are implemented.
[Explicit retry](design/explicit-retry.md) requires verified retry-safe evidence.
[Delayed retry](design/delayed-retry.md) adds durable explicit schedules and cancellation.
[Repair progress guards](design/repair-progress.md) bound fixed-DAG repair admissions
and repeated candidates. [Receiver-side fences](design/remote-effect-boundary.md)
can persist before delivery and block late transactional Mnesia mutations across
receiver restart. Dynamic repair planning and production distributed delivery remain on the
[implementation backlog](design/embedded-implementation-plan.md).

The opt-in [host sender outbox](design/durable-outbox.md) retains exact delivery and
fence intent with bounded durable claims, backoff and current authorization. Hosts
supply authenticated transport, evidence verification and dispatcher supervision;
sender restart never resets limits or automatically resumes engine workflows.
The [remote host example](../../examples/remote_host/README.md) connects that boundary
to public SDK adapters with authenticated loopback requests and a pinned receiver
incarnation. Workflow reconciliation and continuation remain explicit commands.

Hosts can perform a bounded offline [standalone import](design/standalone-import.md)
of supported generic records through the SDK. It preserves original identity and
recovery evidence; historical coding-product conversion is a separate host concern.

## Retained host evidence

The generic [attempt-report ledger](design/attempt-reports.md) retains host-supplied
identities and absolute measurement revisions outside rolling activity. Commands
require dedicated authority, exact target binding, revision checks and reasons;
workflow totals read one effective report per retained attempt. Mnesia schema 9
fences older writers, with a backup before upgrading nonempty namespaces. Reports
are unverified observations and do not change billing or execution outcomes.
[Artifact lifecycle](design/artifact-availability.md) keeps bytes, expiry and archival
with the host; native restore alone cannot recover external objects.

## Observability

The implemented [API telemetry](design/api-telemetry.md) uses bounded ephemeral ETS
counters/histograms, a separately authorized SDK query and Prometheus exposition.
Workflow history and accounting remain durable Mnesia evidence. Hosts own external
metric storage and alerting.

[ADR 0008](decisions/0008-optional-opentelemetry-tracing.md) accepts optional
OpenTelemetry tracing for cross-process/service correlation, with host-owned
sampling/export and bounded overhead. Implementation and qualification are pending;
no Collector or tracing backend is currently required by Loom.

See [ADR 0006](decisions/0006-native-elixir-loom-code.md), the
[SDK guide](../../packages/loom_elixir/README.md) and
[Loom Code guide](../../packages/loom_code/README.md). The former seven-application
standalone architecture is retained in Git history, not in the generic platform.
