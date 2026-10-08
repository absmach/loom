# Agentic AI infrastructure: competition and product direction

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

**Research date:** 2026-09-25
**Status:** Research and recommendations; not a claim of implemented service capabilities
**Local baseline:** Loom `4947897`; [current architecture](../../internal/architecture.md) and
[Loom, Airlock and Atomic](loom-airlock-atomic.md)
**Audience:** Product, engineering and prospective integration partners

## Recommendation

Make **agentic AI execution infrastructure** the primary product direction.
Position Loom plus Airlock as a platform for running agents that use tools, produce
artifacts and change business systems, with durable execution, explicit authority,
bounded spending and inspectable recovery. Atomic is the first substantial client
and proving ground; the platform must also serve an independent non-coding client.

**Trigger.dev and Inngest are the primary product competitors for the agent
developer experience.** Hatchet is the closest orchestration architecture comparison. LangSmith Deployment and
Amazon Bedrock AgentCore are major comparisons for the integrated platform.
Temporal and Restate establish the durability alternatives. Oban Pro/Web and DBOS
remain important for embedded adoption, but should not define our primary market.

The initial customer hypothesis is a software or platform team building agents
that execute code, operate browsers or mutate customer systems and need control
over where execution happens. Start with a narrow, demanding workflow they already
operate. Validate demand outside the owned products before broadening the platform.

Suggested positioning, to use as a **target promise until delivered**:

> Run agents across your infrastructure with durable progress, controlled tools
> and spending, approvals tied to evidence, and recoverable business actions.

Our opportunity is reducing the integration and operational work needed to deliver
that promise. It is not established technical exclusivity. Competitors already
cover substantial parts of it, and buyers can assemble alternatives.

## Research method and limits

This review uses official vendor documentation and repositories, linked beside
claims. Sources were accessed on the research date; most are living documentation,
not pinned releases. The Oban Pro overview identifies v1.8.0. Deployment editions,
availability and commercial terms must be rechecked for a specific procurement or
benchmark. This is not a market-share ranking, a license review or a performance
benchmark. No competitor deployment or failure test was run for this document.

The scope covers all competitors discussed in our architecture review, plus the
adjacent agent deployment, sandbox, gateway and observability products that affect
this direction. It is a prioritized landscape, not an exhaustive directory of
agent frameworks or every cloud provider. “Not assessed” does not mean “missing.”
Our strategic conclusions are judgments based on the documented capabilities.

Read the comparison at three levels: a replacement for Loom orchestration, a
replacement for Airlock execution, and a bundle that replaces the combined product.
A workflow engine, sandbox provider and telemetry service may together be the
actual alternative a customer evaluates.

## Competitive map

Priority means research/product relevance, not market size or product quality.

| Priority | Product | Main overlap | What we must compare |
| --- | --- | --- | --- |
| Direct | [Trigger.dev](https://trigger.dev/docs/introduction) | Durable agents and task execution | Time to first agent, streaming, waits and deployment experience |
| Direct | [Inngest](https://www.inngest.com/docs/learn/durable-agents) | Durable agent loops and event coordination | Dynamic steps, resumability, delegation and application integration |
| Direct | [Hatchet](https://docs.hatchet.run/v1) | Shared orchestration and remote workers | Submission, dispatch, recovery, fairness and operator experience |
| Direct platform | [LangSmith Deployment](https://docs.langchain.com/langsmith/deployment) | Agent hosting and lifecycle | Framework integration, state, streaming, deployment and sandbox experience |
| Direct platform | [Amazon Bedrock AgentCore](https://docs.aws.amazon.com/bedrock-agentcore/latest/devguide/what-is-bedrock-agentcore.html) | Agent runtime, identity, tools and governance | Complete path from agent invocation to authorized business action |
| Durability alternative | [Temporal](https://docs.temporal.io/activities) | Workflows, activities and recovery | Correctness contracts, operational effort and integration code |
| Durability alternative | [Restate](https://docs.restate.dev/foundations/key-concepts) | Durable services and state | Service calls, stateful agents, waits and failure behavior |
| Embedded alternative | [DBOS](https://docs.dbos.dev/architecture) | Application-integrated durable execution | Adoption effort and operational footprint |
| Embedded alternative | [Oban Pro](https://oban.pro/docs/pro/overview.html) / [Web](https://oban.pro/web) | Jobs, workflows and operational UI | Embedded developer experience and distributed capacity controls |
| Broader orchestration | [Kestra](https://kestra.io/docs) | Declarative workflows and integrations | Authoring and operations; avoid chasing its full integration catalog |
| Broader orchestration | [Conductor OSS](https://conductor-oss.github.io/conductor/devguide/architecture/index.html) | Explicit workflows and external workers | Task contracts, dynamic composition and service integration |
| Cloud platform | [Cloudflare Agents](https://developers.cloudflare.com/agents/) | Stateful agent runtime and tools | Integrated developer experience and session lifecycle |
| Execution layer | [E2B](https://docs.e2b.dev/) | Agent sandboxes | Environment creation, persistence and code execution |
| Execution layer | [Daytona](https://www.daytona.io/docs/sandboxes) | Agent compute environments | Workspace lifecycle, developer tools and snapshots |
| Execution layer | [Modal](https://modal.com/docs/guide/sandboxes) | Programmatic sandbox compute | Execution provisioning and workload placement |
| Adjacent / integrate | [Langfuse](https://langfuse.com/docs) | Agent tracing and evaluations | Evidence exchange and troubleshooting workflow |
| Adjacent / integrate | [LiteLLM](https://docs.litellm.ai/docs/simple_proxy) | Model gateway and spend controls | Credential/policy integration and accounting boundaries |

## Direct orchestration and agent platform comparisons

### Product priority: Trigger.dev and Inngest

Both put agents and reduced infrastructure work at the center of their current
positioning. Trigger.dev presents a path from TypeScript agent code to deployed
execution and frontend streaming. Inngest emphasizes adding durable steps and
flow control to an existing application. These are the developer journeys Loom
must be compared against, even when Hatchet is the closer topology match.
[Trigger.dev](https://trigger.dev/), [Inngest](https://www.inngest.com/).

Prioritize their onboarding, code-to-run path, live feedback, waiting/recovery
experience and run investigation. A technically strong engine with an awkward
client or an opaque dashboard will not answer the same customer need. The
[dashboard organization proposal](agentic-dashboard-organization.md) turns this
comparison into navigation, run-detail and attention-inbox recommendations.


### Hatchet

**Documented:** A service with an API, scheduler and independently deployed workers,
with PostgreSQL as its authoritative store. Workers connect over bidirectional
gRPC. Task execution is at least once; application code must tolerate retries.
Cloud and self-hosted options share the programming model.
[Architecture and guarantees](https://docs.hatchet.run/v1/architecture-and-guarantees),
[deployment models](https://docs.hatchet.run/v1/cloud-vs-oss).

**Why it matters:** This is close to our selected Loom Server architecture. A
separate engine, PostgreSQL, external workers and a dashboard cannot distinguish
us. Its documented Python, TypeScript, Go and Ruby clients also make our current
Elixir-only public SDK a market-access gap.
[SDK and platform overview](https://docs.hatchet.run/v1).

**Our response:** Compare the same Atomic-shaped workflow, including sandbox loss,
revoked authority and a committed effect whose response disappears. Measure how
much integration code and operator effort each solution requires. Do not imply
Hatchet cannot support those cases through application code.

### Trigger.dev

**Documented:** TypeScript tasks and agents with retries, queues, waits, tracing,
streaming and elastic execution. Its agent experience includes approval waitpoints,
frontend streaming and AI call measurements. The core is Apache-2.0 licensed, with
cloud and self-hosted deployment.
[Introduction and capabilities](https://trigger.dev/docs/introduction).

**Why it matters:** It competes for the application developer who wants a working
agent quickly, including execution hosting rather than only coordination.

**Our response:** Offer a short path from an existing agent to a remote, observable
run. Provide streaming and approval integration that application developers can
use without learning Erlang. Our first service must feel complete at this narrow
scale; exposing low-level engine operations alone will compare poorly. Investigate
the exact checkpoint/restart and sandbox isolation profile before making any
execution guarantee comparison.

### Inngest

**Documented:** Agent loops can create durable steps dynamically, reuse retained
results during recovery, wait for external events and invoke other functions or
sub-agents. Its APIs support the combination of nondeterministic agent decisions
and reproducible recovery of recorded steps.
[Durable agents](https://www.inngest.com/docs/learn/durable-agents).

Self-hosting is documented separately; assess its configuration and operational
requirements independently from the managed offering.
[Self-hosting](https://www.inngest.com/docs/self-hosting).

**Why it matters:** Agent workloads do not always have a complete DAG known before
execution. Durable waits and dynamic loops are baseline expectations in this market.

**Our response:** Define an explicit agent continuation/checkpoint contract. An
opaque thirty-minute operation with logs is insufficient if recovery repeats the
whole agent conversation. Distinguish retries of an execution attempt from new
model decisions and bounded repair. Do not attempt transparent arbitrary-code
replay across every language in the first release.

### LangGraph and LangSmith Deployment

**Documented:** LangGraph has thread checkpoints and stores for state across
interactions. This supports recovery, conversation continuity and human interaction.
[Persistence](https://docs.langchain.com/oss/python/langgraph/persistence).

LangSmith Deployment adds an agent runtime with streaming and scaling, offers
cloud/hybrid/self-hosted arrangements, and documents support for other frameworks
through adapters. Enterprise deployment and standalone-server licensing differ
from simply using the open-source graph library.
[Deployment and editions](https://docs.langchain.com/langsmith/deployment).

LangSmith also documents sandboxes with snapshots, permissions, restricted egress
and an outbound authentication proxy, plus third-party sandbox integrations.
[Sandboxes](https://docs.langchain.com/langsmith/sandboxes).

**Why it matters:** This is a direct challenge to the combined Loom/Airlock idea.
Calling ourselves framework-neutral or combining deployment with sandboxes is
not enough to establish an advantage.

**Our response:** Prove a coherent path from artifact creation to evidence-bound
approval, domain authorization and receipted mutation. Support existing frameworks
through a clearly defined recovery boundary. Do not require customers to rewrite
all agent reasoning as a Loom graph just to use the execution service.

### Amazon Bedrock AgentCore

**Documented:** Modular agent infrastructure includes runtime, identity, gateway,
code execution, browser execution, memory, observability, evaluations and policy.
The service supports multiple frameworks and models; it is not confined to one
model family. Its policy capability can intercept tool calls through the gateway.
[AgentCore overview](https://docs.aws.amazon.com/bedrock-agentcore/latest/devguide/what-is-bedrock-agentcore.html).

**Why it matters:** It competes for the complete infrastructure budget. Model
neutrality, tool policy and sandbox execution are already advertised together.

**Our response:** Test demand for a portable, customer-operated deployment with
explicit recovery and business-effect contracts. That is a narrower proposition
than reproducing the AWS service catalog. Customers comfortable with AWS-managed
infrastructure may prefer its integrated offering; we need evidence that our
chosen customers value the additional control and integration model.

## Durability and embedded alternatives

### Temporal

**Documented:** Activities run on workers and can perform nondeterministic work.
Temporal recommends idempotent activities because retries can repeat effects;
heartbeat details can carry recovery checkpoints. The platform supports a
self-hosted service or Temporal Cloud.
[Activities](https://docs.temporal.io/activities),
[platform overview](https://docs.temporal.io/).

**Why it matters:** Customers can place agent code and sandbox control inside
activities and use Temporal as their orchestrator. Durable execution is already
an available foundation, including for agents.

**Our response:** Compare operational and integration effort on a representative
agent workflow. Make receipts, scoped authority, approvals and sandbox evidence
convenient to implement together. Avoid claiming stronger universal exactly-once
external effects: Loom also needs cooperation from the effect receiver.

### Restate

**Documented:** A server journals execution for SDK-enabled service handlers, with
durable calls, timers, idempotent request handling and state in virtual objects
and workflows. Services run separately from the server; single-node and HA
server deployment are documented.
[Architecture and execution concepts](https://docs.restate.dev/foundations/key-concepts).

**Why it matters:** It competes on turning ordinary application code into reliable
services and agents, rather than requiring every operation to be authored as a
predefined graph.

**Our response:** Make durable agent continuations and calls understandable in the
client language. Benchmark the exact external-effect uncertainty window and
application receipts, not broad marketing phrases about exactly-once execution.
Do not confuse our current single-owner restart recovery with a qualified HA service.

### DBOS

**Documented:** An embedded library checkpoints workflows and steps in PostgreSQL;
no separate orchestration server is required for that base architecture. Distributed
execution uses shared system-database state, and DBOS Conductor supplies recovery
coordination and operational tooling. DBOS Conductor is distinct from Conductor OSS.
[Architecture](https://docs.dbos.dev/architecture).

**Why it matters:** It is a close alternative for teams wanting durable behavior
with little extra infrastructure, including teams outside the BEAM ecosystem.

**Our response:** Keep embedded Loom viable while focusing new product delivery
on agent infrastructure. Judge the API service by the value of shared authority,
execution management and operations it adds, because it also adds a network and
operational boundary.

### Oban, Oban Pro and Oban Web

These are complementary components, not three competing orchestration products.

| Component | Responsibility | Availability at research date |
| --- | --- | --- |
| Oban | Base job processing, persistence, scheduling and retries | Free/open-source foundation |
| Oban Pro | Advanced execution: workflows, batches, global/rate limits, queue partitioning, signals and runtime configuration | Commercial extension |
| Oban Web | Operational UI: jobs, metrics, queues, controls and supported workflow views | Free/open source; some features require Pro execution capabilities |

[Pro capabilities](https://oban.pro/docs/pro/overview.html),
[Web features](https://oban.pro/web), [plans](https://oban.pro/pricing).

Web works with ordinary Oban; Pro does not require Web. Together they provide
advanced execution and its operator interface. Web's repository also documents a
standalone Docker dashboard. A standalone dashboard does not turn Oban into the
same kind of remote orchestration service as Loom Server.
[Web repository](https://github.com/oban-bg/oban_web).

Oban now offers Elixir and Python products. Pro's standard pricing is $150/month,
or $1,620/year, for one application and unlimited nodes, with platform selection
at purchase. Those figures describe the subscription, not hosted compute or a
complete agent infrastructure bill.
[Current plans and application definition](https://oban.pro/pricing).

**Our response:** Oban remains the most concrete embedded Elixir alternative.
Use it as a benchmark for simplicity, job operations and capacity management.
Agent infrastructure should drive Loom's roadmap rather than trying to reproduce
every Pro feature or compete mainly on subscription price.

## Broader workflow platforms

| Product | Documented overlap | Strategic response |
| --- | --- | --- |
| Kestra | Declarative orchestration, plugins, scheduled/event-driven workflows and approval processes. [Documentation](https://kestra.io/docs). | Learn from authoring and operations. Keep our first use cases centered on agent execution rather than building a general integration catalog. Pin the edition before comparing governance features. |
| Conductor OSS | A workflow evaluator schedules tasks for external polling workers, exposed through APIs; worker code is separate from the coordinator. [Architecture](https://conductor-oss.github.io/conductor/devguide/architecture/index.html). | Explicit task definitions and a language-independent worker protocol are established patterns. Compare composition and failure handling rather than claiming novelty for those boundaries. |
| Cloudflare Agents | A hosted agent stack combines durable identity/state, sessions, scheduling, connections, recovery and tools such as sandbox execution and browsers. [Agents architecture](https://developers.cloudflare.com/agents/). | Compete on the customer need for deployment control and execution contracts. Treat its integrated onboarding and session experience as a serious developer-experience reference. |

## Sandbox, gateway and observability competition

These products overlap with parts of Airlock or the combined platform. They can
also become integration targets; they need not all be displaced.

| Product | Documented capability | Implication for Loom and Airlock |
| --- | --- | --- |
| E2B | Linux sandboxes with SDKs, templates and pause/resume persistence. [Overview](https://docs.e2b.dev/). | Compare the effort to run an existing coding/tool agent. Consider a future runner adapter if customer demand supports it. |
| Daytona | Programmatic agent environments with lifecycle controls, snapshots and tools for source/process interaction. [Sandboxes](https://www.daytona.io/docs/sandboxes), [persistence](https://www.daytona.io/docs/en/persistence/). | Persistent agent workspaces and lifecycle ergonomics need deliberate design. A workspace snapshot alone does not settle an external business effect. |
| Modal | Programmatic containers for untrusted/generated code, with command execution and configurable environments. [Sandboxes](https://modal.com/docs/guide/sandboxes). | Compute provisioning is its own product category. Keep execution providers replaceable rather than making a new general compute cloud the initial goal. |
| Langfuse | Tracing, prompt management, evaluations, datasets and experiments. [Documentation](https://langfuse.com/docs). | Exchange trace/evaluation identifiers and evidence. Build Loom's operational decisions and recovery views; avoid reproducing an entire evaluation studio. |
| LiteLLM | Gateway routing, authentication, spend tracking, budgets and rate limits. [Gateway docs](https://docs.litellm.ai/docs/simple_proxy). | A model proxy or cost counter is not differentiation. Integrate where useful while retaining Loom attempt authority, accurate attribution and Atomic's billing policy. |

Proposed adapters here are not existing Airlock capabilities. Its currently
inspected runners are Kubernetes, Firecracker and development Host. Choose one
real isolation profile for the first service integration; do not build every
provider adapter before proving the end-to-end product.

## What the combined platform must deliver

The comparison below is a **customer requirement matrix**, not an unsupported
checkmark ranking of competitors. Rival evidence identifies why a requirement is
already relevant; it does not establish that every rival implements it identically.

| Customer requirement | Competitive evidence | Loom/Airlock position today | Required next move |
| --- | --- | --- | --- |
| Use from an ordinary application API | Hatchet and LangSmith expose service models | In-process Elixir SDK; shared service planned | Versioned, scoped service API with command receipts and reconnectable events |
| Keep agent progress through failure | Inngest, Temporal, Restate, DBOS and LangGraph document retained execution/state | Durable workflow/attempt foundations; no general cross-language agent checkpoint contract | Persist explicit continuations and decisions; define what a worker can recover |
| Execute tools in a controlled environment | E2B, Daytona, Modal, LangSmith and AgentCore | Airlock exists separately; Loom adapter pending | Bind execution identity to sandbox, gateway and verified runner capabilities |
| Stop or revoke a running agent | AgentCore documents identity and policy; workflow platforms expose cancellation | Generic cancellation/fence foundations; distributed handover unimplemented | Distinguish stop request, authority revocation, observed process stop and settled effects |
| Approve the exact proposed action | Multiple products offer human waits/approvals | Generic gates and retained evidence implemented in bounded profiles | Bind approval to artifact digest, action, scope, attempt and policy version across APIs |
| Bound spend across failures and concurrency | LiteLLM budgets; workflow capacity controls | Accounting/reservation foundations; Airlock usage callback is best effort | Durable call capture, idempotent settlement, per-account admission and explicit unknown usage |
| Understand and fix a failed run | Rival dashboards and agent tracing products | Existing Loom dashboard and evidence views | Connect authority, sandbox, tool, effect receipt and usage in one operational timeline |
| Share execution across applications | Hatchet service; cloud agent platforms | Scoped instances; service isolation/fairness not qualified | Two independent clients, fair capacity and trusted identities |
| Operate a production deployment | Rival managed/self-hosted offerings | PostgreSQL migration complete for revised development scope; single-owner profile | Package the supported service topology and qualify only its stated limits |

Local implementation statements derive from [current architecture](../../internal/architecture.md),
[D6 evidence](../d6-qualification.md), [PG-6 closure](../pg6-release-qualification.md)
and the [integration gap analysis](loom-airlock-atomic.md). Those records do not
establish parity with a competitor's distributed platform.

## Where we should differentiate

### 1. Approved actions with recoverable outcomes

Make the central product experience an agent proposing a concrete action and a
system deciding whether it may happen, applying it through a durable receipt and
showing the resulting business state.

For example: an agent builds candidate artifact A; verification V applies to A;
a user approves A under policy P; Atomic conditionally publishes A. If the reply
is lost after publication commits, Loom reconciles the original receipt. If the
candidate changes to B, the old approval cannot authorize B. An outdated worker
cannot publish after its mutation grant is superseded.

This is a differentiation hypothesis about an integrated experience, not a claim
that other engines cannot implement the same protocol. Show the user the evidence
and permitted recovery action; do not leave the entire experience to custom glue.

### 2. Authority that follows execution

Bind workflow, attempt, worker generation, tool permissions, sandbox and model
gateway token. Preserve application authorization at the business boundary.
Provide a real revocation/handover protocol, including behavior during partitions.
A remote status read followed by an unrelated database write does not provide
atomic authorization. Keep Atomic's transactional mutation checks.

The framework chooses a proposed next action; Loom and the execution integration
control which actions can proceed. Infrastructure should not depend on the model
obeying a prompt to enforce permissions or budgets.

### 3. Cost and recovery with useful evidence

Retain operation identities, checkpoints, artifact references and provider usage
so that operators can distinguish completed, failed and unknown work. Preserve
budgets across retries. Admit concurrent spending against reservations; a final
cost total alone cannot stop overspend. Record estimates, provider observations
and billing settlement separately, including incomplete evidence.

Airlock's current completion callback is not a durable capture guarantee. Repair
that boundary before making billing-grade claims. Where a provider offers neither
idempotency nor a result lookup, a crash can leave a real uncertainty window;
report it instead of promising never to repeat or lose a paid call.

### 4. Bring an existing agent and choose where it runs

Keep reasoning frameworks and model providers replaceable. Begin with plain
worker functions and one framework adapter; make the execution and evidence
contracts reusable. Customer-controlled workers and a straightforward private
deployment are useful buying criteria to test, not unique features by themselves.

If a framework checkpoints its inner conversation, it owns that inner state;
Loom owns the surrounding execution attempt and business workflow. Define the
handover explicitly. The framework must not independently replace a Loom-owned
attempt or repeat an irreversible effect after Loom has revoked authority.

## Dashboard as part of the product

The [dashboard organization proposal](agentic-dashboard-organization.md) compares
public Trigger.dev and Inngest UI documentation with the current Loom implementation.
It recommends Runs as the daily entry point with horizontal All runs, Metrics,
Usage and Execution tabs for the current data; an actionable Needs attention inbox;
and a timeline with a contextual inspector alongside the existing graph. Scoped
Sessions, Usage and Execution pages follow as their service contracts become
available, with one canonical home for each operational control.

The dashboard should explain agent work and permit correct intervention. Tie
artifacts, evaluations, approvals, authority, sandbox state and receipts to the
same run/attempt. Preserve the engine as the state authority and distinguish
observed usage from estimated cost and billing settlement. Ship useful investigation
before building a general analytics studio.

## What should not define the product

A PostgreSQL store, BEAM implementation, graph view, retries, human waits or generic
“multi-agent support” are useful capabilities but weak standalone positioning.
Likewise, self-hosting and model neutrality are already offered in this market.
The competitor profiles above document these overlaps.

Keep the engine generic, but prioritize agent workloads in SDK examples, packaging,
operator screens and integration acceptance. Maintain embedded compatibility
without making the Elixir ecosystem the only entry point. Avoid spending the next
cycle on a broad plugin marketplace, prompt IDE, model hosting, vector database,
long-term memory product, visual no-code builder or general compute cloud.
Integrate specialized products when they solve those needs.

## Recommended delivery order

This order refines the accepted [service integration slices](loom-airlock-atomic.md#bounded-delivery-and-validation).
It is a recommendation, not a claim that the work has been scheduled or completed.

| Stage | Deliverable | Evidence needed to advance |
| --- | --- | --- |
| 1. One usable service path | Authenticated submission, query, events, cancellation and worker completion; one coordinator and PostgreSQL | Separate client and worker complete a deterministic run; duplicate submission returns the original run |
| 2. One controlled execution path | Airlock adapter, one sandbox profile, scoped gateway credentials, authority and effect receipts | Worker loss and revoked authority produce correct observable outcomes; lost commit reply reconciles |
| 3. Atomic as a real client | Generation, verification and authorized publication through APIs; migrate and remove replaced scheduler | Atomic no longer orchestrates migrated jobs, while domain fences and publication checks remain |
| 4. Agent developer entry point | Python client/worker SDK, then TypeScript; explicit checkpoint/continuation contract and streamed progress | Existing agent integrated without private APIs; recovery resumes at a documented boundary |
| 5. Demonstrate generality | Independent non-coding app, per-application credentials and quotas, retained usage and artifact evidence | Same platform handles both clients without adding product-specific engine or dashboard code |
| 6. External pilot package | Install/upgrade/recovery docs, retention, trace export, supportable deployment limits | External team can deploy, diagnose and operate the chosen workflow; record remaining manual work |

Build the minimal Elixir network client needed for Atomic during stage 1. Python
is the recommended first external SDK because the researched field gives it broad
coverage; validate this order with prospective users. TypeScript follows for web
application integration, or moves first if the first external pilot requires it.
These SDKs consume the same wire protocol and should not become independent
workflow engines.

Introduce the minimum checkpoint and authority semantics needed by Atomic in the
earlier stages. Stage 4 makes those usable by external agent developers; it does
not defer recovery correctness until after migration. Likewise, necessary capacity
and usage controls must exist before admitting the corresponding paid workload.
Complete optional tracing integration before broader remote-executor qualification,
as required by the existing service direction.

## A small comparison that can change our decisions

Do one representative comparison after the first working service path. Start with
**Hatchet plus the same execution worker**, so we isolate orchestration differences.
Use the same domain receiver and receipt logic on both sides. If an external pilot
prefers LangSmith or Trigger.dev, add that alternative for the pilot's workload.
Do not deploy every product in this landscape as a prerequisite to implementation.

Use a deterministic agent fixture producing an artifact, verification evidence,
an approval request and a conditional domain mutation. Cover only the important
boundaries: duplicate submission, worker loss, revocation/cancellation and a lost
reply after the mutation commits. Reuse existing storage tests; do not reopen the
PostgreSQL migration qualification or start a large load campaign.

Record:

| Measure | Decision it informs |
| --- | --- |
| Time to first successful run from a clean checkout | Is onboarding competitive? |
| Product integration code and services required | Does the platform remove meaningful work? |
| Completed work repeated after a failure | Is the checkpoint boundary useful? |
| Time and manual actions to settle an uncertain outcome | Can operators recover safely and understand why? |
| Behavior of revoked credentials and stale mutation grants | Does authority actually follow ownership? |
| Accounting completeness and duplicate settlement | Can the customer trust budgets and usage? |
| Components and procedures to deploy, upgrade and restore | Is the documented operating model realistic? |

Measure identical workloads and state the tested versions, topology and limitations.
Do not use vendor task-throughput figures as our benchmark. If the comparator
supports the target scenario with materially less integration effort and our
specialized controls add no practical value, revisit the generic coordinator
investment. Any alternate backend must still leave one orchestration authority;
do not wrap one independently retrying workflow engine inside another.

## Adoption and commercial direction

Recruit a small set of external teams with costly tool actions, long-running
execution or approval requirements. Ask for their current incident and workflow,
not a speculative feature wish list. Atomic proves the technology can support a
real product; it does not establish external willingness to adopt or pay.

A reasonable initial package is a self-hosted service plus customer-operated
workers, one supported Airlock runtime, an SDK, dashboard and two complete examples.
Consider managed coordination after the operating model is demonstrated. Hosting
arbitrary customer code introduces a further isolation and operational scope that
a managed coordinator alone does not solve.

Treat transparent deployment options and an inspectable protocol as adoption
assets. Decide open-source/commercial packaging explicitly later. Do not choose
pricing from competitor subscription numbers alone: model calls, sandbox compute,
state/history retention, operation counts and support all affect cost. Prefer a
metering model customers can forecast, and validate it with pilot workloads.

The evidence of progress should be a team removing its custom orchestration and
incident-recovery code while retaining business control. Atomic's removal of its
scheduler is the first such result we should deliver.

## Research follow-ups

- Before a direct comparison, pin product versions, hosting edition and worker SDK;
  inspect cancellation, idempotency retention, checkpoint granularity and upgrades.
- Before promising private deployment, verify actual runtime isolation, egress,
  credential revocation, artifact access and retention on our supported topology.
- During external pilots, validate the SDK language order, demand for customer-owned
  infrastructure, and whether approval/effect recovery is a buying reason.
- Revisit this landscape when a pilot names a different alternative or before
  publishing competitive claims. A fresh product page is not new benchmark evidence.
