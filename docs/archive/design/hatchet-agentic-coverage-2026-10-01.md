# Hatchet and agentic AI coverage review

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

**Reviewed October 1, 2026. Status: researched assessment and proposed priorities.**

Loom does **not** yet cover Hatchet's full publicly documented feature surface.
The [dashboard concept](dashboard-concept/README.md) covers much of the operational
navigation, but navigation is not an execution capability. Loom has substantial
implemented foundations for fixed workflows, exact decisions, effect recovery and
agent evidence. Its largest gaps are a usable shared service, durable dynamic agent
continuations, external signals, distributed admission/routing and execution hosting.

The next design iteration should show an agent being configured, invoked, observed,
interrupted and recovered—not only an operator approving an already-created run.
Some missing screens can use existing Loom contracts; others must remain visibly
proposed until new engine or integration contracts exist.

## Scope and evidence

This review covers the feature families advertised on the [Hatchet homepage][h-home]
and its [current documentation index][h-index], with detailed checks of the features
that affect agent execution. It also samples Inngest, Trigger.dev, LangGraph,
AgentCore and Langfuse for agent-specific requirements. It is not an exhaustive
audit of every SDK method, paid plan, integration or deployment option. No competitor
was deployed or benchmarked, and no logged-in commercial dashboard was inspected.

Hatchet statements below describe documented capabilities, not independently
verified guarantees. Loom statements come from current guides, implementation and
contract tests; engine qualification suites were not rerun for this research task.
Historical Mnesia-era records are not current storage/deployment instructions.

**Implemented** means there is a current Loom contract for the stated scope.
**Partial** means there is a narrower foundation, with the gap specified.
**Gap** means no equivalent shipped contract was found in the inspected public
surface. **Host-owned** means an intentional integration boundary, not completed
integration. Every screen in the separate static concept is simulated regardless
of the corresponding production feature's status.

## Hatchet coverage matrix

### Execution and reliability

| Capability and Hatchet evidence | Loom today | Current mockups and required change |
| --- | --- | --- |
| Code-defined tasks and DAGs. [Tasks and workflows][h-index] | **Implemented:** registered operation/version pairs, immutable fixed DAGs, dependency outputs and bounded definitions. | Graph and Workflows represented. Add a definition detail with input contract, policy and exact version. |
| Shared API service and polyglot workers. [Architecture][h-architecture] | **Gap:** in-process Erlang/Elixir SDK is shipped; a shared authenticated service and production remote worker protocol are planned. A loopback remote example is not the service. | Workspace and worker screens imply the target architecture. Add onboarding/connection states; distinguish actual instance from application labels. |
| Durable dynamic tasks and loops. [Durable tasks][h-durable] | **Gap:** fixed-DAG continuation and bounded repairs are not arbitrary agent-loop checkpoint/replay. An opaque agent operation may need to restart its inner work. | Missing checkpoint/iteration inspection and recovered-loop states. Show the recovery boundary explicitly. |
| Runtime child spawning and joins. [Child spawning][h-children] | **Partial:** host-declared child submissions and retained parent-attempt links exist. No native parent join, failure aggregation, cancellation propagation or shared child budget. | Mock Sessions is not a child execution tree. Add exact lineage using existing reads; label future join/cancel semantics separately. |
| Durable sleeps, event waits and slot release. [Waits][h-waits], [eviction][h-eviction] | **Partial:** gates and dependency waits exist; delayed retry is narrow. No general durable sleep/signal race contract or eviction/restoration of an agent stack. | Add wait reason, matching event, deadline, response and timeout states. Do not portray gate approval as a generic message channel. |
| Automatic retries with backoff. [Retry policies][h-retries] | **Partial:** explicit immediate/delayed retry needs exact host-verified retry-safe evidence. Native generic workflow tasks are initialized with one automatic attempt. No equivalent public general backoff policy. | Recovery screen checks an outcome but omits eligible retry, backoff policy and retry history flows. |
| Scheduling and execution timeouts. [Timeouts][h-timeouts] | **Partial:** persisted workflow deadline and bounded operation/process execution exist. Separate configurable queue/execution timeouts and timeout extension are not equivalent current contracts. | Surface deadline, queue wait, execution duration and the precise timeout cause. |
| Cancellation and manual/bulk retry. [Bulk actions][h-bulk] | **Implemented, bounded:** exact cancel, external cancellation, explicit retry and batches of up to 20 frozen targets with individual results. This is not unconstrained replay. | Important omission: add cancel confirmation, retry eligibility, frozen bulk selection and mixed-result receipt. |
| Pause one workflow definition while other work continues. [Pausing][h-pause] | **Partial:** schedule pause and instance local-capacity zero exist. Neither is definition-wide pause with independent queued/dropped trigger policy. | Show the scope of each pause. Do not use one ambiguous Pause action for all three. |
| Trigger deduplication. [Idempotency][h-idempotency] | **Partial/different:** durable command identity, input digest and host run identity support exact replay/conflict handling. No equivalent public TTL/status-key deduplication configuration. | Add submission receipt, duplicate delivery and changed-payload conflict states. |
| Transactional durable state and restart. [Guarantees][h-architecture] | **Implemented within profile:** PostgreSQL, atomic commands/receipts and one active owner with fencing. Uncertain external effects need inspection. | Keep the uncertainty workflow; add disconnected, restored, incompatible-definition and unknown-command-result states. |

Loom evidence: [architecture](../../internal/architecture.md), [SDK](../../../packages/loom_elixir/lib/loom.ex),
[workflow task construction](../../../apps/loom_core/src/loom_workflow.erl),
[native schemas](../../../apps/loom_core/src/loom_protocol.erl),
[explicit retry](explicit-retry.md), [continuation](workflow-continuation.md),
[child-run boundaries](child-runs.md), [bulk retry](bulk-retry.md).

### Triggers, scheduling and resource control

| Capability and Hatchet evidence | Loom today | Current mockups and required change |
| --- | --- | --- |
| One-time future submissions. [Scheduled runs][h-scheduled] | **Partial:** exact delayed retry is implemented; it is not general schedule-any-new-workflow, reschedule and delete. | Scheduled runs currently illustrates delayed retries only. Add a distinct new-run scheduling proposal. |
| Cron expressions. [Cron][h-cron] | **Partial:** recurring fixed UTC intervals, immutable templates, pause/resume, manual occurrence and explicit coalesce/skip behavior. No cron expression parser or calendar scheduling contract. | The Cron jobs screen is a **proposal**, now explicitly labeled. Never pass its expressions to the interval API. |
| Event-triggered workflows and payload filters. [Events][h-events] | **Gap:** engine audit events and subscriptions are output history, not an incoming event bus or trigger/filter catalog. Hosts can submit from their own event handlers. | Current Events is an audit stream. Add a separate inbound event/delivery view and matching-trigger inspection. |
| Authenticated webhook ingestion. [Webhooks][h-webhooks] | **Host-owned / gap as a platform feature:** no shipped webhook endpoint/catalog. | Mock endpoint is explicitly fictional. Missing signature failure, duplicate delivery, rejected scope and retry/dead-letter states. |
| Bulk submission and automatic input batching. [Bulk triggering][h-bulk-run], [batch tasks][h-batch] | **Gap:** bulk cancellation/retry is not bulk new-run ingestion or coalescing many inputs into one handler. | Add only when ingestion volume justifies it; distinguish per-item results from batch status. Hatchet labels batch tasks beta. |
| Worker slots and concurrent admission. [Concurrency][h-concurrency] | **Implemented, narrower:** shared local worker ceiling, durable outstanding-operation reservations and host-reported remote inventory. | Workers and Capacity represent this. Add queued/admitted/dispatched distinctions and separate local from remote capacity. |
| Fairness and priority. [Concurrency][h-concurrency], [priority][h-priority] | **Partial:** capacity manager rotates between workflow/project queues and contains priority ordering. Public generic submission/step schemas do not expose configurable priorities or tenant-key fairness policies. | Do not claim fairness is wholly absent. Add per-scope backlog, oldest wait, active slots and policy explanation when service contracts exist. |
| Static/dynamic rate limits. [Rate limits][h-rate] | **Gap:** concurrency and budget ceilings do not enforce requests/tokens per time window. No public native token-bucket/window limiter found. | Existing rate-policy table is a proposal. Add provider, model, tenant, RPM/TPM units, reset time and throttling reason. |
| Worker affinity, sticky execution and weighted slot use. [Assignment][h-assignment] | **Host-owned / gap as distributed scheduler policy:** operation registrations and eligibility reports do not implement weighted remote placement. | Add eligibility/routing explanation, required capabilities, compatible versions and unavailable placement. |
| Worker autoscaling. [Autoscaling][h-autoscale] | **Gap:** inventory is not a scaler, remote dispatch system or autoscaling metrics contract. | Add desired/observed workers, backlog age and scaling reason only for a real executor integration. |
| Managed control plane and self-hosting. [Cloud versus OSS][h-cloud] | **Partial:** embedded customer-operated deployment exists. Shared service, HA and fleet-scale qualification remain separate work. | Organization and environment controls are target UI, not delivered service administration. |
| Managed compute shown in the supplied screenshot | **Host-owned / planned:** sandbox inventory does not create or isolate compute. Loom–Airlock integration is not shipped. | Sandboxes is not parity with managed worker/container provisioning. Current public cloud docs describe customer-supplied workers; the screenshot's managed-compute edition/lifecycle was not independently verified. |

Loom evidence: [schedules](recurring-schedules.md), [schedule SDK](../../../packages/loom_elixir/lib/loom/schedule.ex),
[delayed retry](delayed-retry.md), [capacity manager](../../../apps/loom_core/src/loom_capacity_manager.erl),
[service resource contract](dashboard-service-resources.md), [executor inventory](executor-inventory.md),
[admission holds](../../../apps/loom_core/src/loom_admission_hold.erl),
[service and Airlock target](loom-airlock-atomic.md).

### Observability, access and developer experience

| Capability and Hatchet evidence | Loom today | Current mockups and required change |
| --- | --- | --- |
| Run discovery, graph, timing, inputs/outputs and metadata. [Observability][h-observe] | **Implemented, bounded:** scoped cohorts, retained attempts, graph/timeline, evidence, artifacts and saved views. | Broadly represented. Missing a complete input/metadata inspector, real saved-view interaction and earlier-attempt navigation. |
| Logs and cross-run search. [Logging][h-logs] | **Partial:** authorized retained attempt activity with redaction, search, follow/pause and cursor gaps. Not a global unrestricted log-search service. | Run Logs works as a fixture. Add retention-gap, truncated, disconnected and unavailable evidence states. |
| Agent response streaming to an application. [Streaming][h-stream] | **Partial:** acknowledged SDK activity/event subscriptions and LiveView updates exist. They are not a documented public HTTP/SSE/WebSocket agent-response channel or frontend SDK. | Missing live agent output, reconnect/cursor behavior and final-result distinction. A log-follow switch is insufficient. |
| Distributed tracing. [OpenTelemetry][h-otel] | **Partial:** retained model/tool spans and parent links exist; cross-service W3C context and OTel export remain planned. | Add trace correlation from run → model/tool → host effect → sandbox. Timeline bars alone do not establish distributed tracing. |
| Prometheus, dashboards and alerts. Hatchet's documented cloud tenant metrics endpoint requires a Custom plan. [Metrics][h-metrics], [observability][h-observe] | **Partial:** fleet/cohort queries and authorized API telemetry exposition exist. No shipped alert-rule evaluator or notification delivery service found. API counters are not workflow-completion counters. | Add alert rule/incident detail, delivery outcome, last observation and quiet/stale states; link to the attention inbox. |
| Roles, payload visibility, organizations, SSO and groups. [Roles][h-roles], [index][h-index] | **Partial / host-owned:** current host authorization, scoped reads, exact command authority and redaction exist. No Loom-owned identity/SSO/member administration. | Organization is a proposal. Add role-restricted and payload-withheld states; use host identity rather than build another identity provider. Edition availability needs separate procurement review. |
| SDKs, local development and coding-agent integrations. [SDK overview][h-index], [agent use case][h-agents] | **Partial:** Erlang/Elixir and optional coding CLI adapters. No shipped Python/TypeScript remote SDK or Loom MCP server. Supporting a CLI process does not prove durable integration with an agent framework. | Missing first-run setup, client snippets, worker connection and framework recovery configuration. |
| Middleware and dependency injection. [Middleware][h-middleware] | **Host-owned:** ordinary host operation modules can wrap execution and share dependencies; no equivalent polyglot middleware product is shipped. | Usually documentation and SDK design, not a new dashboard menu. Hatchet marks this experimental. |
| Versions, environments and deployments. [Code-defined model][h-index], [Trigger.dev][trigger] | **Partial:** pinned definition/operation/policy versions and explicit host environment catalogs exist; no managed deployment, secret distribution or canary rollout service. | Add digest/source/build identity and compatible-worker status to Workflows. Keep deployment management with the host until there is a real lifecycle. |

Loom evidence: [dashboard guide](../../dashboard.md), [agent adapters](../../coding-workflows.md#agent-adapters),
[MCP status](../../tools.md), [activity](model-activity.md), [API telemetry](api-telemetry.md),
[provider spans](provider-spans.md), [resource contracts](dashboard-service-resources.md),
[sessions](dashboard-sessions.md), [model attribution](model-attribution.md).

## Additional requirements for running AI agents

These are our product recommendations, informed by adjacent platforms. They are not
claims that Hatchet lacks the capabilities or that Loom should copy every platform.

| Requirement | Why it matters and current boundary | Recommendation |
| --- | --- | --- |
| Agent continuation and conversation state | Inngest documents model/tool steps in a durable dynamic loop; LangGraph separates thread checkpoints from cross-thread stores. Loom Sessions currently groups runs—it stores no conversation or resumable model state. [Inngest][inngest], [LangGraph][langgraph] | **P0:** choose the recovery owner. Integrate a framework checkpointer or define a bounded Loom continuation contract; retain checkpoint identity, adapter/version compatibility and replay boundaries. Do not create two independent retry owners. |
| Versioned agent execution configuration | A workflow name alone cannot explain which code, prompt, model policy and tool schema produced an answer. Trigger.dev documents agent execution, prompt and observability surfaces. [Trigger.dev][trigger] | **P0:** show a pinned execution manifest under Workflows: code digest, prompt reference/version, model policy, tool permissions, sandbox profile and budgets. A first-class Agents resource requires stable identity/version/lifecycle first. |
| Model and tool call evidence | Loom already has generic activity, spans, model attribution and reported token coverage; the mockups underrepresent them. [Local activity](model-activity.md), [attribution](model-attribution.md) | **P0 UI:** add an inspectable call waterfall and public argument/result summaries with explicit redaction/coverage. Preserve raw/private reasoning exclusion. |
| Model access and spend enforcement | Engine reservations are not hard provider billing limits. Airlock's selected gateway integration is still planned. | **P0 integration:** scope credential references, enforce per-call allowance at the gateway, preserve attempt/call attribution and settle late receipts. Show provider throttling, exhausted allowance and unknown charges. |
| Sandboxed code/browser/tool execution | AgentCore documents isolated runtimes, browser/code tools and identity/policy components. Loom Code's process cleanup does not isolate filesystem/network access. [AgentCore][agentcore], [local adapters](../../coding-workflows.md#agent-adapters) | **P0 for untrusted code:** qualify Airlock runner isolation, scoped credentials, egress, resource limits, artifact transfer, cancellation and verified cleanup. Do not call host execution a sandbox. |
| Tools, MCP and authority | AgentCore treats tool gateway and policy as separate infrastructure. Loom operation authorization exists, but arbitrary nested agent tools are not automatically covered and no Loom MCP server ships. [AgentCore][agentcore], [MCP status](../../tools.md) | **P0:** tool allowlists and scoped grants must be enforced at the actual tool/gateway boundary. Inspect proposed action, authorization result and effect receipt. A tool description is not authority. |
| Long-lived approvals and clarification | Exact candidate approval is a Loom strength. General human replies, durable signals and timeout races are still different work. [Loom gates](embedded-contracts-v1.md), [Hatchet waits][h-waits] | **P0/P1:** add stale/revoked approval, expired wait and clarification UX against explicit contracts. Release compute while waiting, retain budget/effect evidence. |
| Bounded delegation and stuck-loop control | Fixed-DAG repair guards detect repeated candidates/no progress; dynamic child work has no shared tree accounting or joins. [Repair guards](repair-progress.md), [children](child-runs.md) | **P0 with dynamic agents:** maximum iterations, children, duration, output and cumulative cost; declared join/cancel policy; clear stop reasons. New child IDs must not reset limits. |
| Quality evaluation and version comparison | Loom already compares host evaluation evidence with provenance and environment caveats. Langfuse adds datasets, experiments and prompt versions. [Local evaluation comparison](evaluation-comparison.md), [Langfuse][langfuse] | **P1:** expose existing comparison and link external experiment/dataset IDs. Keep “completed” separate from “good answer.” Integrate a full evaluation platform before building one. |
| Durable progress and final answer delivery | Trigger.dev and Hatchet document frontend streaming, with different delivery semantics. [Trigger.dev][trigger], [Hatchet streams][h-stream] | **P0:** define progress vs durable events vs final output, retention, sequence/cursor, reconnect and authorization. Never make a transient stream the only evidence of a final result. |
| Memory and retrieval | Framework memory is a distinct store with its own lifecycle; session grouping is not memory. [LangGraph][langgraph] | **P1 integration:** inspect references, namespace, retention and access without importing a vector database or RAG framework into the engine. |
| Alerts, rollout and operational qualification | A running task can stall or overspend before it fails. A new prompt/tool/worker version can change behavior without an obvious UI signal. | **P1:** stall/budget/queue-age alerts, version correlation, rollback integration and measured workloads. Require HA/soak evidence before promoting a shared platform as production-qualified. |

Priority is a proposed product ordering, not an accepted implementation commitment.
P0 work is required for the corresponding initial service/agent workload; existing
trusted embedded workflows do not need every proposed service feature to remain useful.

## What should change in the design pack

The 22-screen pack is a useful visual foundation, **not a complete agent platform
specification**. Preserve its run/decision investigation, but add these ten design slices:

| Slice | Concrete UI additions | Dependency |
| --- | --- | --- |
| 1. Invoke an agent | Workflow detail → Run dialog → validated input/context → pinned version, execution policy and budget → submission receipt | SDK submission exists; general dashboard launch and service transport need design/integration |
| 2. Inspect an agent turn | Calls view with model/tool waterfall, reported model, usage coverage, arguments/results and exact attempt | Mostly existing evidence contracts; richer redacted payload summaries are host-owned |
| 3. Inspect delegation | Parent/child tree, exact originating call and each child's independent status | Existing lineage reads; join/cancel/aggregate cost remain proposed |
| 4. Recover a loop | Last checkpoint, persisted decision, remaining limits, compatible version, resume vs new run | New continuation/framework contract |
| 5. Wait for a person or event | Correlation, deadline, queued answer, accepted/applied receipt, expiry and duplicate response | Approval gate exists; generic signal/clarification contract does not |
| 6. Perform recovery operations | Cancel, check outcome, verified retry, retry-at-time, frozen bulk selection and mixed receipts | Mostly existing native actions; preserve exact semantics |
| 7. Explain admission and routing | Queue age, fairness key, priority, worker capability, provider RPM/TPM and budget hold | Local foundations exist; distributed/rate policies are new |
| 8. Inspect quality and versions | Baseline → selected evaluation, subject fingerprint, evaluator/environment compatibility and prompt/code references | Existing comparisons plus host metadata |
| 9. Manage integrations and execution | Inbound event delivery, trigger match, worker onboarding, sandbox profile, tool grants, credential references and confirmed cleanup | Service, host and Airlock integration |
| 10. Operate under failure | Alerts, stale data, lost connection, unavailable artifact, withheld payload, expired cursor, stale command and unknown command result | Existing boundaries plus missing alerts/streaming integration |

**Specific corrections to the existing pack:** Cron expression support is now
labeled proposed; Scheduled runs remains explicitly a delayed-retry illustration;
Webhooks is not a deployed endpoint; Events is not an inbound event bus; Sessions
is not conversational memory; Sandboxes is not provisioning; worker health is not
proof of eligibility; reported tokens are not verified charges. Add full input and
metadata inspection even if it stays within Execution rather than a new sidebar item.

## Navigation naming recommendation

Keep **Needs attention** as the sidebar label and page title. It describes the
current mix of approvals, uncertain outcomes, blocked work and recovery decisions.
**Inbox** is a useful internal description, but as a product label it can imply
messages, unread counts, assignment and dismissal that Loom has not established.

Recommended presentation for the next design iteration:

- Sidebar: **Needs attention**, with a count of unresolved items in the authorized
  scope. Opening an item does not resolve it or decrement the count.
- Overview action: **View needs attention**, matching the destination label.
- Proposed filter groups: **All**, **Approvals**, **Recovery** and **Blocked**.
  Preserve all six existing attention reasons and their details; these groups
  must not silently exclude an existing category.
- Add **Questions** only when a supported human-clarification contract exists.
- Empty state: **Nothing needs your attention.** Show it only after a successful
  query; loading, unavailable data and restricted access need distinct states.

The page remains independent of the Runs creation-date filter so old unresolved
work stays discoverable. This recommendation adds no read/unread, dismissal or
assignment semantics. It does not change the current preview interactions.

## Recommended next UI increments

| Order | Addition | Placement and dependency |
| --- | --- | --- |
| First | Launch an agent with validated input, pinned version, tools and budget | **Run** action under Workflows; connect the submission flow to authorized host/service contracts |
| First | Inspect model/tool calls, usage and child-agent activity | **Calls** and **Children** tabs inside a run; use existing evidence and lineage reads |
| First | Cancel, retry safely and compare evaluations | Run actions and an evaluation view; expose existing bounded contracts |
| Next | Recover dynamic agent loops from checkpoints | Checkpoint and recovery details inside a run; requires a continuation/framework contract |
| Next | Wait for human input or external events, with deadlines | Run waiting state; actionable human requests appear in Needs attention; generic waits require backend work |
| Next | Coordinate child agents and bound aggregate work | Child-agent tree and execution policy; joins, cancellation propagation and shared limits require backend work |
| Next | Explain provider throttling and queue admission | Capacity & limits; provider rate enforcement and distributed policies require backend work |

The shared service and qualified sandbox execution path remain prerequisites for
the corresponding remote workloads. Add webhook delivery inspection, calendar
scheduling and alerts after the core agent journey, according to actual workload
needs. Prefer existing screens and run tabs over adding a sidebar item for every
capability. These are recommendations, not claims that the features are shipped.

## Delivery order and acceptance examples

1. **Complete the interaction specification using existing contracts.** Add agent
   invocation, model/tool evidence, child lineage, evaluation comparison and the
   real recovery/bulk operations. Every button names its target and consequence.
2. **Ship one usable service-to-executor path.** Implement scoped service APIs, one
   initial client language chosen by the first consumer, worker identity/delivery,
   progress streaming and one qualified Airlock runner. Two independent products
   must submit/observe/cancel their own work without seeing each other's records.
3. **Qualify durable dynamic agents.** Kill a worker after a completed model step,
   restart from retained state, and prove earlier completed work is reused. Lose
   an acknowledgement after an external effect and prove it is inspected rather
   than repeated. Define the ambiguous checkpoint/commit window explicitly.
4. **Add waits and bounded delegation.** Race a reply against timeout/cancellation;
   send duplicate and early events; fail one child; verify join policy, revocation,
   budget propagation and no orphaned work. Waiting must release execution capacity.
5. **Qualify shared resource controls and operations.** Flood one tenant while
   another submits interactive work; verify the declared fairness and rate policy,
   bound spend under concurrent calls, test late usage receipts, and measure queue
   age/recovery. Add alerts and ingestion/calendar scheduling for actual workloads.

Keep domain acceptance in Lydian/Synth/Atomic and credential/isolation policy at
the gateway/executor boundary. Loom should own generic orchestration, durable
coordination and evidence. Memory stores, evaluation studios, identity providers
and compute clouds should first be integrations, not additional products to build.

## Comparison cautions that affect the design

- Hatchet's durable-task replay assumes deterministic code between checkpoints and
  moves external effects into child tasks. Its architecture still describes
  at-least-once task execution. Do not generalize checkpointing into universal
  exactly-once external effects. [Durable tasks][h-durable], [guarantees][h-architecture]
- Hatchet's documented stream drops messages published before a consumer starts.
  Its stream is not evidence of durable resumable delivery. Loom should specify its
  own reconnect contract rather than copy a streaming badge. [Streaming][h-stream]
- Hatchet priority orders runs within a workflow; it is not a blanket global ordering
  across different workflows. Its autoscaling page describes APIs/metrics that an
  external scaler consumes. [Priority][h-priority], [autoscaling][h-autoscale]
- Hatchet's batch tasks are beta and middleware is experimental. A feature checklist
  should preserve these maturity distinctions. [Batch tasks][h-batch], [middleware][h-middleware]
- No parity percentage is assigned: a screenshot, a host extension point, a tested
  bounded contract and a production shared service are different units of coverage.

## Sources

All links were reviewed or used as the public feature inventory on October 1, 2026.
Detailed findings cite their supporting page locally. These pages are mutable;
pin a release and edition before making a contractual comparison.

[h-home]: https://hatchet.run/
[h-index]: https://docs.hatchet.run/v1
[h-agents]: https://hatchet.run/use-cases/ai-agents
[h-architecture]: https://docs.hatchet.run/v1/architecture-and-guarantees
[h-durable]: https://docs.hatchet.run/v1/durable-tasks
[h-children]: https://docs.hatchet.run/v1/child-spawning
[h-waits]: https://docs.hatchet.run/v1/durable-event-waits
[h-eviction]: https://docs.hatchet.run/v1/task-eviction
[h-retries]: https://docs.hatchet.run/v1/retry-policies
[h-timeouts]: https://docs.hatchet.run/v1/timeouts
[h-bulk]: https://docs.hatchet.run/v1/bulk-retries-and-cancellations
[h-pause]: https://docs.hatchet.run/v1/pausing-workflows
[h-idempotency]: https://docs.hatchet.run/v1/idempotency
[h-scheduled]: https://docs.hatchet.run/v1/scheduled-runs
[h-cron]: https://docs.hatchet.run/v1/cron-runs
[h-events]: https://docs.hatchet.run/v1/events
[h-webhooks]: https://docs.hatchet.run/v1/webhooks
[h-bulk-run]: https://docs.hatchet.run/v1/bulk-run
[h-batch]: https://docs.hatchet.run/v1/batch-tasks
[h-concurrency]: https://docs.hatchet.run/v1/concurrency
[h-priority]: https://docs.hatchet.run/v1/priority
[h-rate]: https://docs.hatchet.run/v1/rate-limits
[h-assignment]: https://docs.hatchet.run/v1/advanced-assignment
[h-autoscale]: https://docs.hatchet.run/v1/autoscaling-workers
[h-cloud]: https://docs.hatchet.run/v1/cloud-vs-oss
[h-observe]: https://hatchet.run/platform/observability
[h-logs]: https://docs.hatchet.run/v1/logging
[h-stream]: https://docs.hatchet.run/v1/streaming
[h-otel]: https://docs.hatchet.run/v1/opentelemetry
[h-metrics]: https://docs.hatchet.run/v1/prometheus-metrics
[h-roles]: https://docs.hatchet.run/v1/user-roles
[h-middleware]: https://docs.hatchet.run/v1/middleware
[inngest]: https://www.inngest.com/docs/durable-execution/durable-agents
[trigger]: https://trigger.dev/docs/introduction
[langgraph]: https://docs.langchain.com/oss/python/langgraph/persistence
[agentcore]: https://docs.aws.amazon.com/bedrock-agentcore/latest/devguide/what-is-bedrock-agentcore.html
[langfuse]: https://langfuse.com/docs
