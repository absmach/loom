%% Read-only retained attempt discovery. Caller authorizes and supplies records
%% from one store snapshot. No operation payload, log or inferred interval escapes.
-module(loom_attempt_history).
-include_lib("loom_store/include/loom_store.hrl").
-export([page/3]).

page(Project, Records, Query) ->
    W = loom_workflow:metadata(Project),
    Groups = lists:foldl(fun(E, Acc) ->
        maps:update_with(E#execution.task_id, fun(Es) -> [E | Es] end, [E], Acc)
    end, #{}, [E || E <- Records, E#execution.project_id =:= Project#project.id]),
    Rows = lists:append([step_rows(S, W, Groups) || S <- maps:get(steps, maps:get(definition, W))]),
    StepTimings = [step_timing(S, W, Groups) || S <- maps:get(steps, maps:get(definition, W))],
    Limit = maps:get(limit, Query), Total = length(Rows),
    Binding = digest({maps:get(instance_id, W), maps:get(scope, maps:get(context, W)), Project#project.id, Limit}),
    Membership = digest([{maps:get(step, R), identity(maps:get(attempt, R))} || R <- Rows]),
    case decode(maps:get(cursor, Query, <<>>), Binding, Membership, Total, Limit) of
        {error, _} = Error -> Error;
        {ok, Offset} ->
            Times = [T || R <- Rows, A <- [maps:get(attempt, R)], is_map(A),
                K <- [queued_at_unix_ms, started_at_unix_ms, finished_at_unix_ms],
                T <- [maps:get(K, A)], is_integer(T), T >= 0],
            WaitTimes = [T || R <- StepTimings, Field <- [approval_wait, dependency_wait], A <- [maps:get(Field, R, #{})],
                K <- [started_at_unix_ms, finished_at_unix_ms],
                T <- [maps:get(K, A, null)], is_integer(T), T >= 0],
            AllTimes = [T || T <- [maps:get(created_at, W, null) | Times ++ WaitTimes], is_integer(T), T >= 0],
            Bounds = case AllTimes of [] -> #{first => null, last => null};
                _ -> #{first => lists:min(AllTimes), last => lists:max(AllTimes)} end,
            PageRows = lists:sublist(lists:nthtail(Offset, Rows), Limit),
            PageSteps = maps:from_list([{maps:get(step, R), true} || R <- PageRows]),
            #{schema_version => 1, workflow_id => Project#project.id,
                workflow_revision => maps:get(revision, W), as_of_unix_ms => erlang:system_time(millisecond),
                rows => PageRows, total_rows => Total,
                step_timings => [T || T <- StepTimings, maps:is_key(maps:get(step, T), PageSteps)],
                total_attempts => length([ok || R <- Rows, maps:get(attempt, R) =/= null]),
                offset => Offset, limit => Limit, timing_bounds => Bounds,
                previous_cursor => case Offset of 0 -> null;
                    _ -> encode(max(0, Offset - Limit), Binding, Membership) end,
                next_cursor => case Offset + Limit < Total of false -> null;
                    true -> encode(Offset + Limit, Binding, Membership) end}
    end.

step_rows(S, W, Groups) ->
    Step = maps:get(id, S), Task = maps:get(Step, maps:get(task_ids, W)),
    Base0 = #{step => Step, kind => maps:get(kind, S)},
    Base = case maps:get(kind, S) of
        gate -> Base0#{approval_wait => loom_approval_timing:projection(W, Task)};
        _ -> Base0
    end,
    Attempts = lists:sort(fun(A, B) -> {A#execution.attempt, A#execution.id} <
        {B#execution.attempt, B#execution.id} end, maps:get(Task, Groups, [])),
    case Attempts of
        [] -> [Base#{status => maps:get(Task, maps:get(statuses, W), waiting_dependencies), attempt => null}];
        _ -> [Base#{status => E#execution.status, attempt => attempt(E)} || E <- Attempts]
    end.

%% Step-level evidence is a separate bounded projection, never attached to an
%% arbitrary attempt. It accompanies every page containing that step.
step_timing(S, W, Groups) ->
    Step = maps:get(id, S), Task = maps:get(Step, maps:get(task_ids, W)),
    Base = #{step => Step, kind => maps:get(kind, S),
        status => maps:get(Task, maps:get(statuses, W), waiting_dependencies),
        retained_attempt_count => length(maps:get(Task, Groups, []))},
    Approval = case maps:get(kind, S) of
        gate -> Base#{approval_wait => loom_approval_timing:projection(W, Task)};
        _ -> Base
    end,
    case maps:get(dependencies, S, []) of
        [] -> Approval;
        _ -> Approval#{dependency_wait => loom_wait_timing:projection(W, Task, dependency)}
    end.

attempt(E) -> #{attempt_id => E#execution.id, number => E#execution.attempt, status => E#execution.status,
    queued_at_unix_ms => nullable(E#execution.queued_at), started_at_unix_ms => nullable(E#execution.started_at),
    finished_at_unix_ms => nullable(E#execution.finished_at), duration_ms => nullable(E#execution.duration_ms)}.
nullable(undefined) -> null;
nullable(V) -> V.
identity(null) -> null;
identity(A) -> {maps:get(number, A), maps:get(attempt_id, A)}.
digest(V) -> binary:encode_hex(crypto:hash(sha256, term_to_binary(V, [deterministic])), lowercase).
encode(Offset, Binding, Membership) ->
    base64:encode(iolist_to_binary(json:encode(#{v => 1, offset => Offset, binding => Binding, membership => Membership}))).
decode(<<>>, _, _, _, _) -> {ok, 0};
decode(Cursor, Binding, Membership, Total, Limit) ->
    try json:decode(base64:decode(Cursor)) of
        #{<<"v">> := 1, <<"offset">> := Offset, <<"binding">> := Binding, <<"membership">> := M} = C
                when map_size(C) =:= 4, is_integer(Offset), Offset >= 0, Offset =< 11024,
                    is_binary(M), byte_size(M) =:= 64, Offset rem Limit =:= 0 ->
            case M =:= Membership of
                false -> loom_workflow:error_result(stale_cursor);
                true when Offset < Total; Offset =:= 0 -> {ok, Offset};
                true -> loom_workflow:error_result(invalid_cursor)
            end;
        _ -> loom_workflow:error_result(invalid_cursor)
    catch _:_ -> loom_workflow:error_result(invalid_cursor) end.
