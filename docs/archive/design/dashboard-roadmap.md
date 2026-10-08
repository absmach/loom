# Dashboard and engine roadmap

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

**Direction accepted:** 2026-09-17. Preserve the current visual language and make
Loom an excellent operational interface for agentic systems. Deliver working
vertical slices through the dashboard, SDK and generic Erlang engine together.
**D-series completion record:** D1 and D2 implemented and validated. D2 includes bounded
attempt inspection, live activity, scoped artifact links and provider qualification
with a live Codex CLI workflow plus offline contracts for the other profiles.
**D3 atomic transitions and recovery: complete for the qualified supported profile.**
**D4 fleet and historical observability: complete for the measured supported profile.**
**D5 bulk operations and scheduling: complete for the bounded single-owner profile.**
**D6 agent operations and product extensions: complete for the generic evidence profile;
the agreed three-item follow-up is also implemented and qualified.** See the [D6 closure record](../d6-qualification.md),
[D3 closure record](../d3-qualification.md), [D4 closure record](../d4-qualification.md),
[D5 closure record](../d5-qualification.md) and [validation record](../validation.md).

**Dashboard UX direction accepted, 2026-09-26:** Hatchet, Trigger.dev and Inngest
are the primary dashboard references. The [accepted dashboard design](agentic-dashboard-organization.md)
and [implementation plan](dashboard-implementation-plan.md) record the delivered
UX-01–09 scope, completed on 2026-09-27: run discovery and investigation, retained
timing, the attention inbox, evidence/accounting, sessions and service resources.
The [competitive review](dashboard-competitive-review-2026-09-26.md) records sources
and local findings. The completed D-series milestones below retain their recorded
scope and evidence; shared-service and Airlock integration remain separate tracks.

## Product principles

- Keep the existing dark theme, typography, graph interaction and embeddable
  Phoenix LiveView architecture. Improve density, accessibility and responsiveness
  through the accepted structural redesign: compact run discovery, horizontal
  navigation and execution context beside evidence.
- The dashboard uses the Control API and Events and Query API. The engine owns
  correctness, state, scheduling and durable history. UI permissions never replace
  native authorization. Products own identity, approval receipts and business policy.
- Keep Loom generic. Deployers integrate individual agents and normalize their
  evidence into the public contracts; the dashboard contains no provider-specific
  parsing or integration requirements. Agents, compilers, browsers and services share execution
  contracts. Coding diffs and repository details belong in Loom Code extensions;
  other products supply their own artifact views through the same extension model.
- [ADR 0011](../../internal/decisions/0011-postgresql-single-durable-store.md) is implemented:
  PostgreSQL is the only durable runtime. The [transition](postgresql-transition.md)
  is complete for its revised development scope. The next accepted direction is
  [Loom plus Airlock with Atomic as an API client](loom-airlock-atomic.md). D1–D6
  stay closed. FluxMQ and Propeller remain deferred.
- Compete on measurable operator outcomes: find a failure, understand its cause,
  inspect evidence, make a safe decision, recover work and account for cost.
  UI screenshots and feature counts alone do not demonstrate superiority.
- Preserve uncertainty. Cancel acceptance is a request, not proof an external
  effect stopped. Never expose retry/resume controls without qualified engine
  semantics. Missing metrics stay unknown rather than displaying invented zeros.

## Competitive baseline — expanded 2026-09-18

Vendor documentation is evidence of advertised capabilities, not an independent
performance or reliability benchmark. Features/editions may change; record dates
and links whenever refreshing this comparison.

| Reference | Relevant capabilities to study | Loom consequence |
| --- | --- | --- |
| [Oban Web](https://oban.pro/web) | Job inspection and individual/bulk actions; queue/node controls; crons; metrics; Pro workflow graphs and retry | Complete operational controls and historical visibility alongside our graph |
| [Oban Pro](https://oban.pro/) | Durable workflows, retries, nested composition, distributed concurrency, rate limits and partitioning | Qualify engine recovery, capacity and fairness before claiming comparable operation |
| [Hatchet observability](https://hatchet.run/platform/observability) | Execution traces, inputs/outputs, searchable logs and OpenTelemetry | Make every attempt explainable with bounded, scoped execution evidence |
| [Hatchet actions](https://docs.hatchet.run/v1/bulk-retries-and-cancellations) | Manual replay and bulk cancellation/replay by IDs or filters | Define auditable, bounded bulk operations and exact replay scope |
| [Temporal](https://docs.temporal.io/temporal) | Durable execution, worker versioning, workflow messages, history rollover and testing tools | Qualify upgrades and improve the public testing experience; design durable input and bounded history |
| [Argo Workflows](https://argo-workflows.readthedocs.io/en/latest/) | Reusable DAG templates, synchronization, artifacts and step memoization | Improve composition and explainable admission; qualify any reuse of deterministic results |
| [Kestra](https://kestra.io/) | Shared orchestration service, declarative/visual authoring, plugins, remote workers and AI execution views | Study for the future service/SaaS track; select useful ideas through concrete qualification scenarios |

**Direction confirmed, 2026-09-18:** continue building Loom. The
[Temporal and Argo design review](workflow-engine-lessons.md) records selected ideas,
acceptance criteria and measurement scenarios. It preserves the embedded architecture
and current D3 completion gates. These are design inputs, not implemented features
or benchmarked parity claims. The D4 review below refreshes these references on 2026-09-19.

Before D1, Loom had live runs/filtering, a selectable graph, attempt/result
inspection, gate evidence, event history and reconnect. It had no operator buttons,
streamed coding-agent activity, worker pages, historical metrics, schedules or
artifact browser. Page counters are not fleet-wide metrics. Existing browser tests
exercise six fixture runs; this is not large-workload qualification.

## Delivery sequence and completion gates

### D1 — Operator actions (first delivery)

**Status:** implemented and validated on 2026-09-17. This completes the operator
action scope below, not the atomic recovery work in D3.

**Dashboard:** approve/reject the selected gate; cancel an active workflow with a
reason; explicit confirmation; fresh authorization; preserve exact reviewed
revision/candidate/evidence; handle stale views and duplicate submission clearly.
Existing host integrations remain read-only unless they opt into actions.

**Core/SDK:** retain native command validation, revision and idempotency checks.
Record the acting user, command ID, target revision and approval bindings or cancel
reason in queryable events. Keep sensitive authority references out of the audit UI.

**Done when:** authorized actions work through a real LiveView; read-only users,
revoked permissions, forged browser targets and stale confirmations cannot mutate
work; host receipt errors deny; replay produces one action event; browser/mobile
checks and independent package release checks pass.

### D2 — Execution evidence and live activity

**Status:** complete for the acceptance scope below, 2026-09-17. The
[D2 qualification matrix](../d2-qualification.md) records each requirement, test,
provider/version boundary and remaining operational limit. Earlier slice notes
below describe their status at delivery, before final qualification.

**First slice, 2026-09-17:** selectable attempt timeline and separately authorized
attempt evidence reads through the native API/SDK. Inspect the persisted input,
output, failure reason and timestamps; search the bounded captured log tail with
bookmarkable attempt/search selection. Missing values, inline omission, invalid
UTF-8, log truncation and unknown redaction are explicit. No new output capture is
enabled by this slice. Live append/query/subscription, producer backpressure,
retention, redaction before storage, follow-tail/pause and scoped artifact links
remain required before marking D2 complete.

**Second slice, 2026-09-17:** opt-in, owner-bound synchronous activity capture with
host redaction before storage, per-attempt sequence/retention/capture bounds,
authorized cursor queries and acknowledged SDK subscriptions. Dashboard follow/pause,
text/level filters and explicit retention-gap/capture-limit notices are implemented.
A deterministic Python process streams 12 redacted records through the real browser;
pause/resume and reconnect preserve those records within retention. Loom Code forwards
validation output lines and allowlisted public provider lifecycle labels. Unknown
provider events/private reasoning are excluded. Broader provider qualification and
scoped artifact links remain; D2 is not yet complete. Bounds are per attempt, not
fleet-wide storage retention or throughput qualification.

**Third slice, 2026-09-17:** optional host artifact catalogs supply bounded labels
and local links for a natively authorized workflow/step/attempt. The demo download
route resolves the current session and rechecks native read and artifact permission
before returning a JSON attachment; saved links fail after revocation or identity
substitution. Catalog failures clear links, and hosts without the callback retain
their existing view. Artifact bytes, ownership, retention and download routes remain
host-owned. Native full-output retrieval and product-specific renderers are not
implemented. Broader provider qualification remains; D2 is not marked complete.

**Final qualification, 2026-09-17:** all five CLI profiles have explicit stream
parsing and offline process fixtures. Larger bounded provider envelopes no longer
disappear at the plain-log limit; only fixed public labels enter activity. Native
completion markers and provider-specific final response selection reject partial
or failed results. Raw CLI output is excluded from process-error evidence. A live
Codex CLI 0.153.4 workflow, using the existing ChatGPT login, passed plan/code/review
with activity visible during execution, cursor catch-up and redacted validation.
No direct LLM API calls or API-key billing were used. Other providers were not run
live; ongoing provider/version qualification is tracked explicitly in the matrix.

**Dashboard:** attempt timeline, searchable/filterable logs, error details, inputs,
outputs and artifact links. Follow-tail and paused inspection; reconnect from a
cursor; explicit truncation/retention/redaction indicators.

**Core/SDK:** versioned append/query/subscription contracts for bounded log chunks
and structured execution events; sequence/attempt identity; backpressure, retention,
redaction and authorization. Do not put unlimited stdout into workflow snapshots.

**Adapters:** Loom Code forwards process output and structured provider events.
Provider/model/tool names are adapter-supplied metadata, not engine enums. Never
collect or display model-private reasoning. Secrets must be redacted before storage.

**Done when:** a real deterministic process streams into the UI, survives a browser
reconnect without loss/duplication within retention, and an abusive producer cannot
exhaust engine/UI memory. No mandatory external logging service.

### D3 — Atomic transitions and recovery

**Status: complete for the [supported recovery profile](../d3-qualification.md),
2026-09-18.** The combined qualification passed all 26 stages and 265 suite tests,
plus package/release and browser checks. The atomic storage foundation is implemented: conditional
commits, transactional admission/transitions/receipts, coherent reads, scoped schema
upgrades with backups, and abrupt-VM rollback/durability tests. Authorized
[outcome inspection](effect-reconciliation.md) now records verified host evidence
through the SDK and dashboard, with bounded supervised checks and restart handling.
Explicit external cancellation now persists its request separately from verified
outcomes, with host-owned fencing and completion/cancellation race fixtures.
The opt-in [host Mnesia effect helper](host-effect-boundary.md) now atomically commits
host mutations/receipts and retains cancellation fences across abrupt VM restarts.
Its [remote receiver qualification](remote-effect-boundary.md) now covers fences
before acceptance, real loopback delivery, lost acknowledgements, duplicate delivery
and a receiver worker surviving sender VM exit.
Opt-in [remote submission adapters](remote-submission.md) now persist verified work
references, enforce separate authority and bounded invocation, and recover lost
acknowledgements without resubmission. Opt-in [outstanding-operation capacity](operation-capacity.md)
now reserves across queued/uncertain attempts and restart, with atomic denial and
terminal release visible in the dashboard. Opt-in [operation budgets](operation-budgets.md)
now reserve integer microunits, persist verified charges and recover late usage receipts
without changing accepted work. Authorized accounting corrections preserve original
settlements and append bounded audit history across replay and abrupt restart.
[Explicit continuation](workflow-continuation.md) now
preserves verified completed work and admits only never-dispatched steps, with durable
attempt limits, original deadlines and authorized dashboard confirmation.
[Explicit retry](explicit-retry.md) now consumes verified retry-safe evidence
with separate authority, retained history and new budget admission. Quiescent full
[backup/restore](backup-restore.md) and bounded generic
[standalone-to-scoped import](standalone-import.md) are qualified. The
[durable sender outbox](durable-outbox.md) now persists bounded delivery/fence claims
and verifies receiver evidence across sender restart. An
[authenticated remote host](../../../examples/remote_host/README.md) now connects it
to public SDK adapters, with restart/reconciliation and capacity/usage qualification.
Opt-in [event retention](event-history.md) now bounds versioned history per workflow,
preserves command audit/receipts and exposes cursor expiry through SDK subscriptions
and dashboard catch-up notices.
General production transport, external effect boundaries beyond Mnesia and
broader archival/receipt lifecycle are explicitly deferred profiles. They do not
extend the closed D3 scope; their future qualification requires separate contracts.
[Delayed verified retry](delayed-retry.md) now persists one explicitly authorized
schedule, rechecks evidence/authority when due and supports exact cancellation.
[Bounded repair guards](repair-progress.md) now count fixed-DAG repair admissions and
stop repeated candidates/unchanged host progress, with verified satisfied-output
passthrough. Dynamic repair planning and graph expansion are not implemented.

**Core:** implement the existing embedded backlog slices 06–09: conditional Mnesia
commits over state/events/intents/command outcomes; schema migrations; acknowledged
crash durability; effect reconciliation, fences and cancellation outcome; persisted
retry/limit/budget semantics. ETS remains explicitly ephemeral.

**Dashboard:** explain suspended runs and recovery evidence; show authorized
reconciliation choices, then retry/replay scope, cost implications and provenance.

**Done when:** crash injection, duplicate/lost completion and racing decisions have
one truthful outcome. Unknown effects never trigger blind replay. UI actions cannot
bypass reconciliation. No claim of exactly-once external effects without a matching
host effect boundary.

### D4 — Fleet and historical observability

**Status: complete for the measured supported profile, 2026-09-19.** The [first cohort slice](workflow-aggregates.md) implements
authorized status totals and terminal-duration coverage across pagination, UTC
creation-range controls and a measured 100/1,000/5,000-record baseline. Page and
totals share one read. The second slice adds an atomic creation index, bounded range
queries,
newest-first bound cursors and schema-2 upgrade/restore checks. The third slice adds
[authorized local worker and step-state visibility](execution-observability.md), with
separate permission for the shared worker ceiling and explicit unknown/limit states.
The fourth slice adds [indexed durable reservation totals](reservation-observability.md),
with separate timestamps/bounds, shared outstanding-limit authority and schema-3
upgrade/restore coverage. The fifth slice adds [finish-time buckets](finish-time-observability.md),
normalized finish rates, failed share and duration percentiles over current terminal
outcomes, with a schema-4 finish index and explicit unknown timestamp coverage.
The sixth slice adds [host-reported executor inventory](executor-inventory.md),
separate authority, stale/unknown health and capacity, and authenticated receiver
health checks without effect dispatch. The seventh slice adds
[current usage aggregation](usage-observability.md): effective verified charges,
unresolved reservations and explicit accounting coverage across all retained
attempts of the authorized creation cohort. The eighth slice adds opt-in
[API telemetry](api-telemetry.md), separate instance-wide authority, fixed counters
and latency histograms, dashboard inspection and authorized Prometheus exposition.
These are API measurements, not durable workflow completions or distributed traces.
The ninth slice adds [host-scoped navigation](host-scoped-navigation.md), with
bounded host catalogs, bookmarkable workspace/instance selection, fresh membership
checks and cleared actions/subscriptions on switches. The final slice adds
[concurrent qualification](dashboard-load-qualification.md), fixes idle heaps and
query contention, and passes the 100/1,000-run, 0/1/8-viewer matrix alongside four
local workers and SDK readers. All 26 release stages and 336 suite tests pass on
the same source. The [closure record](../d4-qualification.md) bounds this claim;
D3's recovery and retained-receipt boundaries remain in force.

**Dashboard:** workers/executors, capacity, queued/running work, wait reasons,
throughput, failure rate and latency over an explicit time range; instance/product
navigation scoped to host authority; useful filters and stable time-based ordering.

**Core/SDK:** authorized aggregate queries, telemetry and bounded retention/indexes;
executor health and capacity/reservation projections; no dashboard scans of private
store tables. Prometheus exposition is implemented; optional OpenTelemetry tracing
is accepted follow-up work under [ADR 0008](../../internal/decisions/0008-optional-opentelemetry-tracing.md),
to be qualified before broader remote-executor deployment support. It is not part
of D4's completed telemetry implementation and does not replace the next D5 slice.

**Done when:** aggregates cover the selected authorized scope and time range across
pagination; display missing/stale data honestly; measure query/render latency and
storage/memory growth at a documented workload.

### D5 — Bulk operations and scheduling

**Status: complete for the [qualified bounded profile](../d5-qualification.md),
2026-09-21.** [Bulk cancellation](bulk-cancellation.md)
provides native/SDK commands for 1..20 exact reviewed run revisions, immutable batch
identity, per-item durable outcomes, current authority and explicit continuation
after interruption. Opt-in dashboard selection across pages/filters, explicit preview
and reason, asynchronous dispatch, visible per-item outcomes and passive reconnect
are implemented. [Bulk retries](bulk-retry.md) bind exact attempts through verified
retry admission, with distinct stored versions and replay. Opt-in dashboard retry
mode, exact step/attempt preview, reason confirmation, typed saved outcomes and
explicit pending continuation are implemented. [Runtime local worker capacity](runtime-capacity.md)
now has native/SDK revision-bound changes, pause/drain/resume and durable receipts,
plus opt-in dashboard editing with exact instance/revision previews, required reasons,
fresh authority and passive saved receipts.
[Runtime outstanding-operation limits](runtime-outstanding-capacity.md) now support
native/SDK administration, durable closure and atomic admission ordering; the
reservation panel observes the effective ceiling. Its independent dashboard editor
now adds finite/closed/unlimited choices, exact confirmation and passive receipts.
[Runtime budget administration](runtime-budget.md) now supplies native/SDK changes
with separate authority, durable receipts, atomic accounting admission and retained
charges/reservations. Its independent dashboard editor now adds finite/zero/disabled
previews, hidden disabled amounts, current authority and passive historical receipts.
[Recurring schedules](recurring-schedules.md) now have a native/SDK fixed-UTC-interval
foundation: immutable templates, pause/resume, manual triggers, scoped history and
receipts, bounded skip/coalesce behavior and durable occurrence/submission identity.
Opt-in dashboard management now adds approved-template paused creation, exact
pause/resume and trigger previews, passive actor-scoped receipts and paged occurrence
history with authorized run links. The closure audit maps each acceptance condition
to the unchanged candidate’s 27-stage release evidence and explicit operating limits.
Calendar/cron and local-timezone rules remain outside the fixed-interval profile.

Bulk selection with a frozen target set/preview, limits, per-item outcomes and audit.
Queue admission controls and runtime capacity changes require explicit engine
commands. Add schedules, trigger history and manual triggering only with durable
schedule ownership, misfire/timezone policy and idempotent occurrence IDs.

**Done when:** retries of a bulk command do not multiply effects; scoped filters
cannot change the confirmed target set; scheduler restart cannot lose or duplicate
an occurrence beyond documented delivery guarantees.

### D6 — Agent operations and product extensions

**Status: complete for the [generic evidence profile](../d6-qualification.md),
2026-09-22; the agreed three-item follow-up is also implemented and qualified.** Loom supplies a
provider-independent evidence contract and dashboard. The deployer talks to agents
and services, normalizes their output and supplies the data Loom can display.
Adding a provider must not require dashboard changes. Provider-specific integration
coverage is not a D6 requirement.

**Implemented generic capabilities:**

- [Activity](model-activity.md): agent/model/tool events and scoped token reports,
  with unknown/partial coverage, redaction and current read authority.
- [Measurements](attempt-measurements.md): retained absolute attempt counters,
  conflicts and workflow totals across retained retries and repairs.
- [Host attempt reports](attempt-reports.md): durable model/source attribution,
  late/corrected absolute measurements, current authority, revision checks and audit history.
- [Model attribution](model-attribution.md): bounded host-supplied reported identities
  distinct from configured labels; hosts can explicitly retain them beyond rolling activity.
- [Product inspection](product-inspection.md), [evaluation provenance](evaluation-provenance.md),
  [comparison](evaluation-comparison.md) and [environment inventories](evaluation-environment.md):
  generic evidence supplied by the host, with explicit unknowns and compatibility checks.
- [Artifact catalogs](artifact-availability.md): authorized host-owned links,
  availability states, sizes and checksums; JSON/patch export and host archival
  responsibilities are settled and expiry/restore boundaries are tested.
- [Approval history](approval-history.md): retained decisions, exact bookmarks and
  navigation to candidate evidence.

Loom Code is one consumer of these contracts. Its CLI parsers, Git evidence,
[candidate patch exporter](candidate-patch-export.md) and provider fixture checks
are optional product integrations. They do not define the dashboard's supported
agent list or its completion gate. Provider changes, credentials, SDK/CLI calls,
model selection and normalization belong to the deployer. Loom validates the
submitted schema, scope, authority and lifecycle; a normalized report does not
become independently verified billing evidence.

**Closure:** the original acceptance gate is satisfied by the qualified coding and
non-coding workflows using the same public contracts and dashboard, without product
fields or policies in the engine. See the [acceptance map and evidence](../d6-qualification.md).
No further D6 feature implementation is required by the agreed scope.

**Explicit follow-up scope accepted and implemented, 2026-09-22:** the user asked
for durable attribution, late/corrected measurements and artifact lifecycle closure
together, after committing/pushing `4d0f5b4`. These are delivered by the generic
attempt-report contract and lifecycle guarantees above; they add no provider-specific
dashboard code. Airlock, shared-service deployment, additional exporters and archive
services remain separate future tracks. See the qualification record for the exact
bounds and test evidence; no further D6 feature is implied by those future tracks.

## PostgreSQL transition — complete for revised scope

The [eight-phase transition](postgresql-transition.md) is complete for the agreed
development scope. PostgreSQL is the only durable runtime; Mnesia runtime code is
removed. [PG-6 closure](../pg6-release-qualification.md) records the reduced smoke
validation and reused evidence, not a broad scale or failover qualification.
Historical D-series implementation notes above retain their original storage
context. The shared service and Airlock integration remain new work.

## Product evolution — shared Loom service (planned)

**Atomic target accepted, 2026-09-25:** Loom plus Airlock supplies the shared
execution platform; Atomic submits work through APIs and removes its replaced
orchestrator after legacy work drains. Domain mutation fencing and authorized
publication stay in Atomic. See [ADR 0012](../../internal/decisions/0012-atomic-as-loom-service-client.md)
and the [integration design, diagrams and bounded delivery slices](loom-airlock-atomic.md).

**Airlock integration accepted, 2026-09-22:** use Airlock (`~/ideas/airlock`) later
to deploy agents in sandboxes and collect their execution information. A host
adapter maps sessions to Loom attempts and submits normalized generic evidence;
the dashboard does not integrate each agent. See
[ADR 0010](../../internal/decisions/0010-airlock-agent-execution.md) for ownership, reporting and
recovery boundaries. This can serve embedded or future shared-service deployments;
Airlock implementation is a separate integration track, not a prerequisite for D6.

**Direction accepted, 2026-09-21:** offer a standalone Loom service alongside
embedded Loom, using the same engine and public contracts. Multiple independent
agentic applications can share a deployment and dashboard with scoped access while
keeping their workers, credentials and business policy. See
[ADR 0009](../../internal/decisions/0009-shared-loom-service.md) for required service work and
the first milestone: two applications, separate workers/identities, one deployment,
and qualified server/worker recovery and access isolation.

This is a separate planned delivery track, not a completed capability or an addition
to D6's current acceptance gate. Network APIs, registration, durable remote-worker
delivery, fairness and operational packaging require their own implementation and
qualification. Current logical instances do not establish production multi-tenant
isolation or high availability. Embedded deployment remains supported.

**Kestra research recorded, 2026-09-21:** treat Kestra as a competitor and a source
of design ideas for the future service/SaaS variant. Later analysis should cover
[workflow authoring and plugins](https://github.com/kestra-io/kestra),
[control/worker separation](https://kestra.io/docs/architecture),
[tenant boundaries and edition restrictions](https://kestra.io/docs/architecture/multi-tenancy),
[agent execution evidence](https://kestra.io/docs/ai-tools/ai-agents), and
[human approval](https://kestra.io/docs/use-cases/approval-processes).
Pin the release and edition when performing that analysis; the documentation review
does not establish tested parity or superiority. Compare a deterministic artifact →
validation → approval → publication workflow, including loss of the completion
response after publication, duplicate delivery, recovery effort and accounting.
This research is deferred to the service track; it does not reopen completed D6
or UX-01–09 work.

## Continuous comparison and release discipline

**D2 review, 2026-09-17:** revisited the baseline pages and official changelogs.
[Oban Web releases](https://github.com/oban-bg/oban_web/releases) distinguish free,
Apache-licensed Web 2.11+ from older commercial versions; Pro features remain a
separate product. The [Pro 1.8 changelog](https://oban.pro/docs/pro/changelog.html)
adds external recorded storage and pruning/archiving, reinforcing that Loom's
per-attempt retention is not a fleet retention policy.
[Hatchet's platform changelog](https://docs.hatchet.run/reference/changelog/platform)
records tenant-scoped logs and workflow log filtering. Our reproduced scenario is
selecting an attempt, following/searching its retained activity, reconnecting and
opening an authorized artifact. Competitor behavior and relative responsiveness
were not benchmarked; their fleet observability does not become a D2 parity claim.

**D4 review, 2026-09-19:** checked the official documentation and release histories.
[Oban Web 2.12](https://oban-web.hexdocs.pm/changelog.html) adds workflow and cron
views; workflow aggregate tables and dynamic cron controls depend on Pro. Its
bounded history-query fix reinforces measuring reads while writes continue.
[Oban Pro](https://oban.pro/docs/pro/changelog.html) remains a separate edition.
[Hatchet](https://docs.hatchet.run/v1) documents worker health, Prometheus and
OpenTelemetry; its [platform changelog](https://docs.hatchet.run/reference/changelog/platform)
remains the source for release changes. [Temporal Web UI](https://docs.temporal.io/web-ui)
exposes namespace-scoped retained executions and filters; the
[UI releases](https://github.com/temporalio/ui/releases) are tracked separately from
the server. [Argo metrics](https://argo-workflows.readthedocs.io/en/latest/metrics/)
and [releases](https://github.com/argoproj/argo-workflows/releases) apply to its
Kubernetes deployment model. These reviews do not establish equivalent licensing,
deployment requirements or measured performance.

The reproduced D4 scenario is filtering retained runs while four local workers
execute new workflows and eight real browser sessions watch lists/details.
Approval-gate transitions, exact scoped counts, responsiveness and viewer cleanup
are checked together. Competitors were not deployed or benchmarked; comparative
latency, memory and operator-step counts remain unknown. See the
[load qualification](dashboard-load-qualification.md) for measured Loom bounds.

For each milestone, and before release qualification:

1. Revisit the official Oban Pro/Web, Hatchet, Temporal and Argo Workflows docs and changelogs. Record the
   review date, links, edition constraints and material changes here or in a dated
   follow-up. This is an engineering review cadence, not a background monitoring job.
2. Choose a concrete operator scenario and reproduce it in our fixtures. Compare
   steps needed, failure explanation, recovery safety and measured responsiveness.
   Mark untested competitor behavior unknown; do not infer absence from silence.
3. Add the required generic contracts/core tests before exposing dependent controls.
4. Validate commands/auth/revocation, keyboard/mobile behavior, reconnect, assets and
   isolated SDK/dashboard consumers. Use paid-agent fixtures only when authorized.
5. Record measured evidence and remaining limitations in `docs/internal/validation.md`.
   Mark a milestone complete only when its acceptance checks pass.

No deadlines or parity percentages are promised without measurement. The first
priority is useful operator control, followed by execution evidence and recovery.
