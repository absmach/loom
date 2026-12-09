%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Explicit, durable admission holds. No dispatch or automatic retry. Old/default
%% definitions retain fail-on-denial semantics; only admission_policy=suspend opts in.
-module(loom_admission_hold).
-include_lib("loom_store/include/loom_store.hrl").
-export([record/2, projection/3, holds/2, check/2, cancellable/3, cancel/3]).

record(P, E) ->
    W = loom_workflow:metadata(P),
    case maps:get(admission_policy, maps:get(definition, W), fail) of
        fail -> {P, E};
        suspend ->
            {Kind, Reason} = case maps:find(budget, E#execution.result) of
                {ok, B} -> {budget_blocked, maps:get(reason, B)};
                error -> {capacity_blocked, maps:get(reason, maps:get(capacity, E#execution.result, #{}), outstanding_limit_reached)}
            end,
            Hold = #{attempt_id => E#execution.id, kind => Kind, reason => Reason,
                since_unix_ms => E#execution.queued_at},
            Holds = (maps:get(admission_holds, W, #{}))#{E#execution.task_id => Hold},
            %% This transaction closes further scheduler dispatch before the task
            %% notification quiesces the rest of the workflow. The denied attempt
            %% is already settled; a crash cannot turn it into uncertain dispatch.
            {P#project{planning_context = #{workflow => W#{admission_holds => Holds, stop_target => suspended}}},
                E#execution{status = denied, finished_at = E#execution.queued_at}}
    end.

holds(P, Options) ->
    W = loom_workflow:metadata(P),
    case lists:member(P#project.status, [active, cancelling, suspended]) of
        false -> [];
        true -> [H#{step_id => Step, current_reason => probe(P, Task, Options)} ||
            {Step, Task} <- maps:to_list(maps:get(task_ids, W)),
            {ok, H} <- [maps:find(Task, maps:get(admission_holds, W, #{}))]]
    end.

check(P, Options) ->
    case [maps:get(current_reason, H) || H <- holds(P, Options), maps:get(current_reason, H) =/= ready] of
        [] -> ready;
        [Reason | _] -> Reason
    end.

probe(P, TaskId, Options) ->
    Store = loom_services:store(Options),
    S = loom_workflow:step(P, TaskId),
    Key = {maps:get(operation, S), maps:get(operation_version, S)},
    case loom_operations:find(Key, Options) =/= error of
        false -> incompatible_resume_contract;
        true ->
            case loom_remote:admit(Options,element(2,loom_operations:find(Key,Options)),P,
                loom_operation_capacity:admit(Store, loom_outstanding_control:limit(Options))) of
                #{reserved := false} = Admission -> maps:get(reason, Admission, outstanding_limit_reached);
                _ ->
                    {ok, Task} = loom_store:get(Store, tasks, TaskId),
                    case loom_budget:admit(Store, P, Task, Options) of
                        {true, _} -> ready;
                        {false, #{budget := #{reason := Reason}}} -> Reason
                    end
            end
    end.

projection(P, Options, Attempts) ->
    #{policy => maps:get(admission_policy, maps:get(definition, loom_workflow:metadata(P)), fail),
        holds => holds(P, Options), cancellable => cancellable(P, Attempts, Options)}.

cancellable(P, Attempts, Options) ->
    W = loom_workflow:metadata(P), Store = loom_services:store(Options),
    P#project.status =:= suspended andalso
        %% A parent with an unresolved child has effects outside its own attempt
        %% list. Never let an empty local list certify that child's cleanup.
        %% The child's own run is the evidence: a restart marks the parent's
        %% step uncertain even when that run had already ended.
        maps:fold(fun(Task, Entry, Acc) -> Acc andalso (lists:member(maps:get(Task, maps:get(statuses, W), uncertain),
            [completed, failed, cancelled, rejected]) orelse children_ended(Entry, Store)) end,
            true, maps:get(children, W, #{})) andalso
        lists:all(fun(E) ->
            settled(E, maps:get(statuses, W)) andalso
            case maps:get(runtime_session, maps:get(remote_worker, E#execution.result, #{}), none) of
                none -> true;
                #{state := stopped} -> true;
                _ -> false
            end
        end, Attempts).

%% Every run the step planned has ended, or was never submitted (a suspended
%% parent submits nothing, and a cancelled one is no ancestor a child may join).
children_ended(#{items := Items}, Store) -> lists:all(fun(I) -> children_ended(I, Store) end, Items);
children_ended(#{workflow_id := Id}, Store) ->
    case loom_store:get(Store, projects, Id) of
        {error, not_found} -> true;
        {ok, #project{status = Status}} -> lists:member(Status, [completed, failed, cancelled, rejected])
    end;
children_ended(_, _) -> false.

%% An attempt is settled when it ended, or when inspection found it safe to
%% repeat: its effect is then known not to matter, whether or not it is ever
%% retried. Without this a run whose other step failed for good (so it can be
%% neither resumed nor retried) could never be cancelled either. An uncertain
%% attempt of a step that already failed is settled too: the engine gave up on
%% it (a lost journaled call in a stopping run fails its step under the default
%% `on_unresolved` policy), so nothing will run it again, and cancelling leaves
%% its effect exactly as unknown as the failed run it would otherwise be.
settled(#execution{status = uncertain, task_id = Task} = E, Statuses) ->
    maps:get(Task, Statuses, undefined) =:= failed orelse is_map(loom_continuation:certificate(E));
settled(E, _) -> lists:member(E#execution.status, [completed, failed, cancelled, denied, superseded, yielded]).

%% End a suspended run whose effects are all settled, and the runtime children it
%% kept while it might still resume.
cancel(Project, Options, Audit) ->
    case cancel_run(Project, Options, Audit) of
        {ok, Saved} -> loom_children:cancel_runtime(Saved, Options), {ok, Saved};
        Error -> Error
    end.

cancel_run(Project, Options, Audit) ->
    Store = loom_services:store(Options),
    loom_store:transaction(Store, fun() ->
        {ok, Current} = loom_store:get(Store, projects, Project#project.id),
        case maps:get(revision, loom_workflow:metadata(Current)) =:= maps:get(<<"expected_revision">>, Audit) of
            false -> loom_workflow:error_result(stale_revision);
            true ->
                Attempts = loom_store:workflow_records(Store, executions, Project#project.id),
                case cancellable(Current, Attempts, Options) of
                    false -> loom_workflow:error_result(incomplete_operation);
                    true ->
                        Tasks = loom_store:workflow_records(Store, tasks, Project#project.id),
                        Next = [case T#task.status of completed -> T; _ -> T#task{status = cancelled} end || T <- Tasks],
                        Statuses = maps:from_list([{T#task.id, T#task.status} || T <- Next]),
                        {ok, loom_workflow:save(Project#project{status = cancelled}, Statuses, Options,
                            workflow_cancelled, Audit, [{tasks, T} || T <- Next])}
                end
        end
    end).
