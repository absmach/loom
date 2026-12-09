%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Host policy resolves current authority; engine configuration never grants it.
-module(loom_authorization).
-export([check/4, actions/0]).
-callback authorize(atom(), map(), map(), map()) -> allow | deny.

%% Every action a policy can be asked about, so that a host can decide on each one.
%% The test suites run with `strict_actions`: an action missing here fails them.
actions() -> [
    activity_append, answer, bulk_cancel, bulk_retry, bulk_select, call_service, cancel, cancel_effect,
    cancel_effect_complete, cancel_retry, capture_usage, child_start, complete, correct_usage,
    correlate_session, execute, gate_decision, lease_activate, lease_prepare, lease_read, lease_release,
    lifecycle_accounting, lifecycle_admin, lifecycle_archive, lifecycle_recovery, list,
    list_event_triggers, list_schedules, manage_budget, manage_capacity, manage_circuit_breakers,
    manage_definition_pause, manage_deployments, manage_event_triggers, manage_outstanding_capacity, manage_pool,
    manage_rate_limits, manage_schedules, manage_step_cache, manage_worker_build, observe_authoring,
    observe_budget, observe_capacity, observe_circuit_breakers, observe_definition_pause, observe_deployments,
    observe_executor, observe_executors, observe_operation, observe_pool, observe_rate_limits,
    observe_resources, observe_sandbox, observe_scores, observe_service, observe_telemetry,
    observe_worker, observe_worker_build, observe_workers, observe_workflow_definition, pause,
    publish_event, read, read_bulk, read_event_trigger, read_memory, read_schedule, reattach, reconcile,
    reconcile_complete, recover_build, repair, report_attempt, report_measurements, request,
    reschedule_timer, reserve_usage, resolve_step, resume, retry, run_schedule, runtime_bound,
    runtime_prepare, runtime_status, runtime_stopped, schedule_retry, score_run, set_breakpoints,
    settle_usage, signal, submit, submit_complete, submit_operation, trigger_schedule, unpause,
    usage_status, worker_claim, worker_complete, worker_discover, worker_heartbeat, worker_journal,
    worker_pending, worker_presence, worker_start, worker_status, worker_stream, write_memory].

check(Options, Action, Context, Resource) ->
    case application:get_env(loom_core, strict_actions, false) andalso not lists:member(Action, actions()) of
        true -> error({unlisted_action, Action});
        false -> ok
    end,
    %% A policy may log, meter or call a host service. Never replay it on a
    %% confirmed SQL rollback, including indirect calls from command helpers.
    case loom_pg_tx:active() of
        true -> error({postgres, authorization_inside_transaction});
        false -> ok
    end,
    case loom_recovery:check(Options,Action) of
        ok -> case loom_recovery:check_scope(Options,Action,Context) of
            ok->policy(Options,Action,Context,Resource); ScopeError->ScopeError end;
        Error -> Error
    end.

policy(Options, Action, Context, Resource) ->
    case maps:get(authorization, Options, undefined) of
        #{module := Module, options := PolicyOptions} ->
            try Module:authorize(Action, Context, Resource, PolicyOptions) of
                allow -> ok;
                _ -> {error, #{schema_version => 1, code => forbidden}}
            catch _:_ -> {error, #{schema_version => 1, code => forbidden}} end;
        _ -> {error, #{schema_version => 1, code => forbidden}}
    end.
