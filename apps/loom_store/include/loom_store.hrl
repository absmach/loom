-ifndef(LOOM_STORE_HRL).
-define(LOOM_STORE_HRL, true).

%% Project.autonomy_level: supervised | trusted   (PRD §6)
%% Project.status: active | evaluating | escalated_for_human_review | completed | failed
-record(project, {
    id,
    objective_document,
    requested_by,
    autonomy_level = supervised,
    status = active,
    created_at,
    planning_context = #{},
    acceptance = #{status => disabled, round => 0, history => []}
}).

-record(objective_document, {
    objective,
    constraints = [],
    non_goals = [],
    suggested_decomposition = [],
    acceptance_criteria = [],
    requested_by,
    autonomy_level = supervised,
    raw,
    clarifications = []
}).

%% Paused initial planning, before a project or task graph exists.
-record(intake, {
    id, objective, mode, options = #{}, owner,
    status = awaiting_clarification, round = 1, question = #{},
    answers = [], planning_context = #{}, project_id, task_count = 0,
    error, created_at, updated_at
}).

%% Task.status: created | waiting_dependencies | ready | running |
%%              validating | reviewing | revision_required |
%%              waiting_for_repair | waiting_for_context | escalated_for_human_review | completed | failed | cancelled
%% Task.retry_policy: #{max_attempts => integer(), attempts => integer()}
%% Task.worker_type: claude_code | codex | ...
-record(task, {
    id,
    project_id,
    title,
    description,
    acceptance_criteria = [],
    dependencies = [],
    priority = normal,
    expected_files = [],
    worker_type,
    timeout,
    retry_policy = #{max_attempts => 3, attempts => 0},
    base_commit,
    branch,
    worktree,
    execution_history = [],
    validation_history = [],
    review_history = [],
    repair_history = [],
    repair_instructions = <<>>,
    status = created,
    requested_by,
    autonomy_level = supervised
}).

%% Execution.status: queued | running | completed | failed | denied | cancelled
%% Logs are retained here for the ETS MVP. A durable backend may move the
%% bytes to separate log storage while preserving log_ref.
-record(execution, {
    id,
    project_id,
    task_id,
    attempt = 1,
    status = running,
    adapter,
    model,
    runtime = local,
    location = #{},
    queued_at,
    started_at,
    heartbeat_at,
    finished_at,
    duration_ms,
    exit_status,
    timed_out = false,
    cancellation = #{},
    branch,
    worktree,
    base_commit,
    commit_sha,
    changed_files = [],
    log_ref,
    output = <<>>,
    token_usage = #{},
    cost,
    result = #{}
}).

-record(review, {
    id,
    project_id,
    task_id,
    verdict,
    feedback = <<>>,
    findings = [],
    reviewer_type = ai,
    autonomy_level = supervised,
    runtime = #{},
    at
}).

-record(merge, {
    id,
    project_id,
    task_id,
    source_branch,
    target_branch,
    commit_sha,
    status,
    approved_by,
    result = #{},
    at
}).

-record(notification, {
    id,
    project_id,
    task_id,
    type,
    recipient,
    status = pending,
    content = #{},
    delivery = #{},
    at
}).

%% Event.type: e.g. objective_intake_submitted, project_created, plan_validated,
%% task_created, task_ready, capacity_granted, capacity_queued, task_started,
%% task_completed, task_failed, validation_succeeded, validation_failed,
%% review_accepted, review_rejected, revision_required,
%% escalated_for_human_review, escalation_resolved, execution_cancelled,
%% task_cancelled_by_operator, merge_approval_required,
%% merge_conflict_detected, merge_failed, merge_completed,
%% notification_sent, notification_failed, project_completed
-record(event, {
    id,
    project_id,
    task_id,
    type,
    payload = #{},
    at
}).

%% Shared, revision-tagged agent findings and clarification requests.
-record(context_item, {
    id, project_id, task_id, execution_id, kind, data = #{},
    status = recorded, blocking = false, answer = undefined,
    resolved_by = undefined, at, event_id, idempotency_key,
    recipient = operator, planner_status = unattempted, planner_reason = undefined,
    planner_evidence = #{}
}).

%% Unused today (no current call sites) and forward-looking; exists only so a
%% durable backend has a record shape to create the `cost_ledger` table
%% against, matching every other entity table's one-record-per-table shape.
-record(cost_ledger_entry, {
    id, data = #{}
}).

-endif.
