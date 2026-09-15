Yes. I would give Loom the following implementation brief. It preserves the standalone coding product while establishing a reusable orchestration library.
Objective: make Loom embeddable in Erlang/Elixir products, with product-owned authorization, execution and business rules. Lydian should be the first integration fixture. Further abstractions should follow concrete requirements from other products.
1. Separate the orchestration core from the coding workflow.
   Keep shared task graphs, scheduling, attempts, questions, review, bounded repair, cancellation and recovery in the core.
   Move Git worktrees, branches, coding commands and merging behind optional workflow adapters. Currently, the project supervisor always starts repository and merge components, and objective acceptance requires a repository with merging enabled.
   A workflow must be able to complete through a product-defined acceptance gate without creating a Git repository or merging a branch. Preserve today’s coding workflow as the default standalone profile.
   Also distinguish a Loom workflow instance from a host application’s project. One Lydian project may contain many authoring workflows.
2. Provide a supported embedded API and supervision entry point.
   Expose structured operations for starting a workflow, submitting an already-defined graph, reading status/events, answering questions, approving a gate and cancelling. Markdown intake should remain an optional front end.
   Accept an instance reference and configuration explicitly. Replace mandatory global process names and application-wide configuration with instance-scoped dependencies. Two embedded instances must coexist without sharing state, capacity or context accidentally.
   Publish versioned Erlang/Elixir-friendly maps at the API boundary; keep internal records private. Document how an Elixir application starts Loom under its supervisor.
   Embedding must not automatically start the CLI/TUI, local command runtime or coding-agent integrations.
3. Introduce a host authorization contract.
   The host supplies trusted scope and actor context, plus authorization callbacks. Loom should have no built-in dependency on Atom or another identity provider.
   Scope should support an application namespace, tenant, product resource and workflow. Enforce it across reads, listings, events, questions, approvals, cancellation and adapter dispatch. Model output must never supply or override authoritative scope.
   Recheck authorization before protected effects and when resuming work. A successful initial submission must not authorize every later operation indefinitely. Missing or unavailable authorization should block protected work.
   Persist safe actor identifiers and authorization references, rather than bearer credentials. Resolve fresh execution authority through the host.
   Preserve standalone operation through an explicitly selected trusted-local policy.
4. Strengthen the storage contract for atomic transitions and effects.
   Loom already has optional Mnesia persistence and restart reconstruction. The missing generic contract is stronger than “add PostgreSQL.”
   Today, task state and its event are written separately. Add a storage operation that atomically commits:
   - A state transition conditional on the expected revision.
   - Its ordered events.
   - Any pending dispatch/notification intent.
   - Its idempotency record.
   Dispatch external work from committed intents, and reconcile uncertain outcomes using stable operation identifiers. Duplicate commands must return the original outcome; conflicting reuse of an identifier must fail.
   Support backend capability checks, schema versions and migrations. ETS can remain a development backend with explicitly weaker guarantees. A durable embedded profile must require the stronger contract.
   Each workflow needs one authoritative store. For Lydian, define a PostgreSQL-backed integration without independently maintaining competing workflow state in Mnesia and Ecto.
5. Add an asynchronous execution adapter alongside the existing synchronous worker adapter.
   The current run(TaskPackage, Options) contract fits local coding agents. Product execution can continue remotely after the calling process disappears.
   Define operations equivalent to:
   - Submit a typed operation with a stable idempotency key.
   - Inspect/reconcile an execution handle.
   - Request cancellation.
   - Receive or retrieve bounded results.
   Include workflow/task/attempt identity, deadlines and a generation or fence sufficient to reject stale results. Keep lifecycle coordination responsive while work runs.
   Separate cancellation requested, cancellation acknowledged and cleanup confirmed. Killing a BEAM process alone must not mean remote execution has stopped.
   For Lydian, this adapter delegates to its existing broker. Loom should not introduce a second queue that independently assigns the same browser execution.
6. Make recovery depend on effect semantics.
   Current recovery inspects Git worktrees to decide whether interrupted coding tasks can resume. Retain that strategy for the coding profile.
   Add an execution recovery contract that can return outcomes such as: still running, completed, safely retryable or uncertain and requiring reconciliation.
   Let trusted adapters declare whether an operation is read-only, idempotent or potentially mutating. Unknown operations must not be automatically retried.
   A clean worktree cannot prove that a browser operation did not send an invitation, change an account or trigger another remote effect. Reconcile accepted results before retrying, and preserve uncertainty when completion cannot be established.
7. Make agent capabilities and acceptance product-controlled.
   Keep existing CLI agents as optional adapters. Support host-provided agents or provider integrations without requiring a coding CLI.
   Agent tasks should receive typed, allowlisted capabilities with validated arguments, bounded results and explicit scope. Credentials should be resolved only at the appropriate execution boundary.
   Questions, findings and review responses need structured, versioned schemas. Keep model assessments separate from authoritative acceptance decisions.
   In Lydian, an agent may propose tests or explain a failure. It cannot approve requirements, weaken acceptance criteria or declare release eligibility. Repair must preserve the original approved objective unless an authorized product operation changes it.
8. Extend capacity and accounting through host hooks.
   Reuse Loom’s existing capacity scheduling and persisted reported costs. Add support for admission reservations, settlement, release and uncertain usage, keyed by stable operation identifiers.
   Concurrent tasks must not all spend the same remaining budget. Replayed results must not charge twice, and missing provider usage must not silently become zero.
   Allow tenant/product-scoped limits and host-defined fairness. Keep billing, subscriptions and account entitlements in the product; Loom only needs the admission and accounting contracts.
9. Provide bounded events and safe projections for host UIs.
   Expose scoped event retrieval with cursors and stable sequence numbers, plus optional subscriptions for live updates. Hosts must be able to rebuild a view after disconnecting.
   Keep raw adapter output separate from safe status projections. Provide payload limits, sensitive-field handling and lifecycle hooks for retention/deletion.
   Store artifact references and metadata where needed. Artifact storage, download authorization and rendering remain product responsibilities.
10. Qualify the embedded profile and preserve standalone behavior.
   Add a small Elixir integration fixture that runs a workflow without Git, local shell execution or a real model. Its fake execution adapter should support delayed completion, cancellation and uncertain outcomes.
   Required tests should cover instance/tenant isolation, permission revocation, duplicate submission, stale completion, concurrent transitions, crashes around dispatch, cancellation races, restart recovery and accounting replay.
   Run the existing standalone coding acceptance tests throughout the refactor. Update the architecture decision to support both deployment modes, and reconcile the README’s outdated persistence claims with the current implementation.
Suggested delivery order: first establish embedded supervision, structured APIs and optional coding components; then scoped authorization, atomic storage and asynchronous execution/recovery; finally integrate one Lydian authoring workflow and refine accounting/events from that experience.
The first acceptance target should be concrete: Lydian supplies confirmed requirements, Loom coordinates a draft test candidate and review, and Lydian decides whether to accept the candidate. It must survive restart and cancellation without duplicate accepted effects or expanded authority.
Keep Atom integration, browser isolation, release eligibility and customer evidence storage in Lydian. Those boundaries allow Loom to be reused across products without accumulating each product’s business model.