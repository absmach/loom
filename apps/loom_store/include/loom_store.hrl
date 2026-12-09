%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

-ifndef(LOOM_STORE_HRL).
-define(LOOM_STORE_HRL, true).

%% Private generic workflow records. Product schemas belong to their applications.
-record(project, {
    id,
    requested_by,
    status = active,
    created_at,
    planning_context = #{}
}).
-record(task, {
    id,
    project_id,
    title,
    dependencies = [],
    priority = normal,
    worker_type,
    retry_policy = #{max_attempts => 1, attempts => 0},
    execution_history = [],
    status = created,
    requested_by
}).
-record(execution, {
    id,
    project_id,
    task_id,
    attempt = 1,
    status = running,
    queued_at,
    started_at,
    heartbeat_at,
    finished_at,
    duration_ms,
    output = <<>>,
    result = #{}
}).
-record(event, {
    id,
    project_id,
    task_id,
    type,
    payload = #{},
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
-record(cost_ledger_entry, {
    id,
    data = #{}
}).

%% Bounded activity history and an optional absolute measurement report. The
%% report is outside the rolling entries; execution state remains scheduler-owned.
-record(activity, {id, data = #{}}).

%% Frozen bulk commands and per-item outcomes; separate from workflow events.
-record(bulk_command, {id, data = #{}}).

%% Instance-wide local worker settings and immutable command receipts.
-record(capacity_control, {id, data = #{}}).

%% Recurring workflow definitions, immutable administration receipts and occurrences.
-record(workflow_schedule, {id, data = #{}}).
-record(schedule_command, {id, data = #{}}).
-record(schedule_occurrence, {id, data = #{}}).
-record(usage_call, {id, data = #{}}).
%% Journaled sub-step of one operation step, keyed {WorkflowId, TaskId, EntryKey}.
-record(journal_entry, {id, data = #{}}).
%% One entry of a run's output stream, keyed {WorkflowId, Sequence}.
-record(stream_entry, {id, data = #{}}).
%% One key of a durable memory store, keyed {Scope, Store, Key}; Key <<>> holds
%% the store's revision counter and key count.
-record(memory_entry, {id, data = #{}}).
-record(resource_lease, {id, data = #{}}).
-record(lease_command, {id, data = #{}}).

-record(lifecycle, {id, data = #{}}).

-endif.
