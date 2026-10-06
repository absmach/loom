# Internal documentation

Maintainer and design material lives here. Instructions for running Loom belong in
the [user documentation](../README.md).

For current implementation work, read [Development](development.md),
[Architecture](architecture.md), [Extending operations](adapters.md) and
[Testing](testing.md). [User guides](../README.md) cover setup and product use.

The [platform PRD](design/loom-platform-prd.md) defines the central agent-first
authoring and operation goal. [Loom product architecture](design/loom-product.md)
describes the agreed product direction, including proposed services and integrations. Dated PG/D-series plans,
ADRs and qualification logs below preserve historical decisions and evidence; use
the current guides for commands and runtime setup.

| Document | Purpose |
| --- | --- |
| [Platform PRD](design/loom-platform-prd.md) | Central agent-first product goal, primary users, AF-01–AF-10 requirements and release acceptance |
| [Agent authoring and operation plan](design/agent-authoring-plan.md) | W19, immediate AF1 slice, A0–A6 deliverables, owners, benchmarks and release gates |
| [Complete implementation programme](design/loom-completion-plan.md) | Current roadmap for backbone, deferred work and foundational agent authoring, with dependencies, release gates and next tasks |
| [Service API coverage](design/service-api-coverage.md) | All 51 facade functions, 57 HTTP routes, worker contracts and remaining client/server coverage |
| [Backbone feature plan](design/backbone-feature-plan.md) | W1–W11 requirements for shared orchestration and Atomic migration |
| [Atomic cancellation and recovery](design/atomic-cancellation.md) | No-start receipts, cleanup-backed reconciliation, restart recovery, late usage and local drain qualification |
| [Hatchet and agentic AI coverage — October 1](design/hatchet-agentic-coverage-2026-10-01.md) | Public feature comparison, implemented versus mocked coverage, agent-runtime gaps and proposed UI priorities |
| [Dashboard concept and mockups — October 1](design/dashboard-concept/README.md) | Proposed complete UI, one operator story, interactive mockups and a screenshot/PDF review pack |
| [Dashboard implementation plan](design/dashboard-implementation-plan.md) | Accepted delivery slices, dependencies, acceptance checks and first execution milestone |
| [Dashboard competitive review — September 26](design/dashboard-competitive-review-2026-09-26.md) | Expanded public UI research, measured local layout issues and prioritized improvements |
| [Agentic dashboard organization](design/agentic-dashboard-organization.md) | Accepted target navigation, run inspector layout, scope semantics and action principles |
| [Agentic AI infrastructure competition](design/agentic-infrastructure-competition.md) | Researched competitor comparisons, product positioning, gaps and recommended delivery priorities |
| [Loom, Airlock and Atomic](design/loom-airlock-atomic.md) | Target service architecture, diagrams, API boundaries and removal of Atomic orchestration |
| [PG-6 release qualification](pg6-release-qualification.md) | Closed for reduced scope: passing small smoke run, reused evidence and historical qualification |
| [PG-5 engine preflight](pg5-engine-preflight.md) | Read-only canonical identity, graph and receipt-binding checks; explicit host-authority boundary |
| [PG-5 closure and migration rehearsal](pg5-migration-rehearsal.md) | Qualified full fixture; legacy test-data transfer waived; PG-5 closed for the revised scope |
| [PG-5 native projection](pg5-native-projection.md) | Inactive native records, collection preservation, resumable projection and remaining semantic gates |
| [PG-5 archive staging](pg5-archive-staging.md) | Resumable admin-only SQL staging, atomic chunk receipts and blocked execution ownership |
| [PG-5 offline export](pg5-offline-export.md) | Pinned schema-9 backup exporter, bounded bundle verification and remaining import scope |
| [PG-4 embedded host](pg4-embedded-host.md) | Two-instance SQL host, fresh package consumers, release recovery and PG-4 closure |
| [PG-4 dashboard host](pg4-dashboard-host.md) | SQL business state, fail-stop host supervision, UI/release and crash recovery |
| [PG-4 remote host](pg4-remote-host.md) | PostgreSQL sender/receiver integration, atomic document writes and seven-VM recovery |
| [PG-4 receiver identity](pg4-receiver-identity.md) | Schema 8, pinned receiver ledgers, replacement protection and upgrade evidence |
| [PG-4 durable outbox](pg4-outbox.md) | PostgreSQL claims, attempt bounds, separate receiver databases and restart recovery |
| [PG-4 host effect receipts](pg4-effects.md) | Atomic host SQL/receipt transactions, cancellation fences and remaining PG-4 scope |
| [PG-3 qualification](pg3-qualification.md) | Closed engine/SDK acceptance, storage bounds, transaction/error audit and final evidence |
| [PG-3 query audit](pg3-query-audit.md) | Scoped reads, paged recovery and native parity |
| [PG-3 accounting and receipt queries](pg3-accounting.md) | SQL totals, correction receipt indexes and paged ledger reads |
| [PG-3 indexed retry and reconciliation discovery](pg3-pending-work.md) | Bounded discovery and pending-work projections |
| [PG-3 authorization and transaction retries](pg3-authorization.md) | Host policy outside SQL retry loops |
| [PG-3 cold workflow recovery](pg3-fresh-vm.md) | Trusted native vocabulary and interrupted workflow recovery in a fresh VM |
| [PG-3 outages and uncertain replies](pg3-outages.md) | Connection loss, process-level COMMIT uncertainty and receipt recovery |
| [PG-3 payload compatibility](pg3-payloads.md) | Public payload boundaries, private codec limits and resolved aggregate-history gap |
| [PG-3 integration](pg3-integration.md) | Engine/SDK configuration, fail-stop ownership and closed phase boundary |
| [PG-2 qualification](pg2-qualification.md) | Transactional SQL store, ownership/fencing, failure evidence and reproduction |
| [PG-1 qualification](pg1-qualification.md) | Foundation evidence, reproduction, limits and fixed later workload gates |
| [PostgreSQL transition](design/postgresql-transition.md) | PostgreSQL migration complete for revised scope; PG-1 through PG-8 closure and evidence limits |
| [Development](development.md) | Build conventions and where changes belong |
| [Current architecture](architecture.md) | Implemented OTP applications, supervision, ownership, and storage |
| [Adapters](adapters.md) | Extension contracts, launch options, and result normalization |
| [Testing](testing.md) | Reproduce deterministic, packaging, and live acceptance checks |
| [Validation history](validation.md) | Consolidated results, confirmed fixes, and evidence limits |
| [Product inspection](design/product-inspection.md) | D6 bounded artifact/evaluation panels and shared coding/non-coding evidence |
| [Candidate patch export](design/candidate-patch-export.md) | Complete bounded Git patches, host download integration and deterministic checks |
| [OpenCode step usage](design/opencode-token-reporting.md) | CLI step counters, cache normalization and limits on attempt coverage |
| [Approval history](design/approval-history.md) | Retained host decisions, exact bookmarks and candidate-attempt navigation |
| [Retained host attempt reports](design/attempt-reports.md) | Durable identities, late/corrected counters, audit bounds and manual testing |
| [D6 qualification](d6-qualification.md) | Closed generic evidence scope, original acceptance map, passing evidence and explicit limits |
| [D5 qualification](d5-qualification.md) | Bulk, runtime controls and recurring schedule acceptance, recovery and operating limits |
| [D4 qualification](d4-qualification.md) | Observability acceptance, concurrent workload and measured operating limits |
| [Coding product requirements](design/product-requirements.md) | Standalone coding behavior preserved during extraction |
| [Standalone implementation plan](design/implementation-plan.md) | Existing coding delivery history and acceptance evidence |
| [Loom product architecture](design/loom-product.md) | Canonical agreed architecture, SDK, dashboard, products and delivery scope |
| [Embedded implementation backlog](design/embedded-implementation-plan.md) | Sequenced code changes, dependencies, acceptance tests and first implementation slice |
| [Native v1 contracts](design/embedded-contracts-v1.md) | Implemented validators, fixture specification, limits and execution invariants |
| [Embedded integration plan](design/embedded-loom.md) | Detailed host contracts, storage, recovery and product qualification |
| [Original integration briefs](design/integration-briefs/README.md) | User-supplied Lydian and Synth requirements retained verbatim |
| [MCP design](design/mcp.md) | Wire protocol, scope enforcement, lifecycle, and limits |
| [Architecture decisions](decisions/README.md) | Structural decisions and their rationale |

## Keeping documentation useful

- Give each topic one canonical home and link to it from related guides.
- Describe current behavior in user guides; keep implementation details here.
- Keep reproducible commands in Testing and dated outcomes in Validation history.
- Update requirements when product scope changes and the plan when work progresses.
- Record structural decisions as ADRs. Git history retains superseded plans and debug logs.
- Use relative links and update incoming links when moving or renaming a document.
