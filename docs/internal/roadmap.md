# Current status and roadmap

Updated 6 November 2026. This is the single active product/status document.
Implementation detail belongs in package references; completed plans and previous
scope agreements remain in the [archive](../archive/README.md).

## Product boundary

Loom is the shared workflow engine/service for agentic applications. Applications
own intent, planning, agent prompts, domain operations, authentication and business
data. Loom supplies durable execution, scoped control/query APIs, scheduling,
approvals, accounting and evidence. Agents should be able to discover, author,
validate, test, deploy and diagnose workflows through documented public interfaces.
Humans retain policy, approval and oversight.

Embedded and shared-service deployment are both supported. Products consume the
same execution contracts; they do not need to copy the scheduler or workflow store.
Jarvis is planned as a separate application using Loom and Airlock. It is not part
of this repository's release. Atomic production rollout and legacy retirement are
deferred; recorded compatibility checks do not imply a production cutover.

## Shipped and implemented

| Area | Current status and source of truth |
| --- | --- |
| Platform release | [v0.1.0](../releases/v0.1.0.md) is tagged and released; later `main` changes are not retroactive release evidence. |
| Engine and persistence | PostgreSQL-only durable runtime, schema 15, explicit ETS fixtures, versioned commands/receipts and scoped authorization. [Configuration](../configuration.md) |
| Workflow execution | Dependencies, approvals, loops, signals, children, effect recovery and accounting. [Execution primitives](../execution-primitives.md) |
| Service and workers | Authenticated HTTP/JSON/SSE, independent client, worker routing/claims, multi-scope worker credentials, journals and bounded recovery. [Server](../../packages/loom_server/README.md) |
| Authoring | CLI/MCP catalogue, advanced workflow schemas, diagnostics, deterministic fixtures, immutable artifacts and reviewed promotion. [Authoring](../authoring.md) |
| Scheduling | IANA timezone cron rules, retained rule snapshots, DST policy and interval schedules. [Scheduling](../scheduling.md) |
| Operations | Pools, Airlock adapter, verified archives, retention, controlled restore, drain and credential rotation. [Operations](../operations.md) |
| Execution accounting | Stable-call reservations/capture, unknown liability, Airlock outbox and optional durable product settlement/no-start acknowledgements. Retail billing stays application-owned. [Reference](execution-accounting.md) |
| Coordinator HA | Opt-in two-candidate profile with PostgreSQL ownership fencing. [HA](../high-availability.md) |
| Dashboard | Run/evidence views, operational controls, stable navigation, persistent disclosures, sectioned Settings and an illustrated built-in user handbook. [Dashboard](../dashboard.md) |
| Coding application | Existing Loom Code package uses public SDK contracts and gated local branch publication. [Coding workflows](../coding-workflows.md) |

The four former release batches are historical milestones. Authoring tooling and
timezone scheduling were delivered; coordinator HA has a bounded tested profile;
live provider/Atomic migration work was deferred when the platform release scope
was selected. These are not four unfinished feature phases to restart.

## Remaining qualification work

| Gate | Evidence still needed |
| --- | --- |
| Independent agent authoring | Reproducible trials using independent agent clients, agreed model/spend limits, frozen tasks and judges, and retained successes, failures and interventions. Deterministic fixtures already pass; model success rates remain unmeasured. |
| Live providers | Execution, cancellation, cleanup and actual usage/accounting evidence from the chosen runtime and deployment. Adapter fixtures cannot establish these live guarantees. |
| HA deployment | Separate-host redundancy, network failure behavior and database promotion in the intended topology. Existing evidence covers two processes on one machine and one PostgreSQL primary. |
| Scale and endurance | Larger retained-history profiles and longer soaks with declared thresholds and actual resource measurements. The recorded ten-minute HA run is not an unrestricted capacity claim. |
| External application migration | Reviewed histories, bounded cohort selection, deployment evidence, rollback and observed drain before any legacy retirement. This requires work and authorization in the owning application repository. |

These gates remain open follow-up work, not hidden prerequisites for using v0.1.0
within its documented profile. See the [evidence index](qualification/README.md)
for candidates, failed attempts, measured limits and retained reports.

## Future product work

The current Settings menu exposes General, Appearance, Members & access,
Integrations, Execution & limits, Data & retention, and Change history. Workspace
naming and authorized history are host-backed; appearance is browser-local;
operational sections link to existing management controls. Retention/redaction
remain explicit host configuration.

Potential later additions include notification delivery/preferences, host-backed
security and credential management, workspace descriptions/icons, and configurable
date/time display. Define persistence, scope, authorization and working behavior
before adding controls. These are candidate additions, not shipped capabilities or
an agreed new release deadline. FluxMQ/Propeller and other application integrations
also remain deferred; no application needs them to start using Loom.

## Maintaining this roadmap

Update this page when scope or status changes. Keep detailed acceptance criteria
with a concrete implementation proposal and move that proposal to the archive when
closed. Do not revive old Atomic rollout requirements or historical release
checklists merely because they are retained in the archive.
