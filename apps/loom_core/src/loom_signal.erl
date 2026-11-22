%% Single-consumption named waits. Deadlines and command receipts are durable;
%% signal arrival never implies authority and cannot reopen a completed wait.
-module(loom_signal).
-include_lib("loom_store/include/loom_store.hrl").
-export([advance/4, deadline/2, action/2, arm/2, on_timeout/2]).

%% Sleeps share the durable deadline map with waits: both commit an absolute
%% deadline when entered, clamped to the workflow deadline, and restart re-arms it.

advance(W, Statuses, Definition, Now) ->
    Deadlines = lists:foldl(fun
        (#{kind := wait, id := Id, timeout_ms := Timeout}, Acc) ->
            Task = maps:get(Id, maps:get(task_ids, W)),
            case maps:get(Task, Statuses, waiting_dependencies) =:= waiting_signal of
                true -> Acc#{Task => maps:get(Task, Acc, min(Now + Timeout, maps:get(deadline, W)))};
                false -> Acc
            end;
        (#{kind := sleep, id := Id, duration_ms := Duration}, Acc) ->
            Task = maps:get(Id, maps:get(task_ids, W)),
            case maps:get(Task, Statuses, waiting_dependencies) =:= sleeping of
                true -> Acc#{Task => maps:get(Task, Acc, min(Now + Duration, maps:get(deadline, W)))};
                false -> Acc
            end;
        (_, Acc) -> Acc
    end, maps:get(wait_deadlines, W, #{}), maps:get(steps, Definition)),
    W#{wait_deadlines => Deadlines}.

deadline(P, TaskId) -> maps:get(TaskId, maps:get(wait_deadlines, loom_workflow:metadata(P), #{}), 0).

arm(#task{status = waiting_signal, project_id = Id, id = TaskId}, O) ->
    {ok, P} = loom_store:get(loom_services:store(O), projects, Id),
    erlang:send_after(max(0, deadline(P, TaskId) - erlang:system_time(millisecond)), self(), signal_timeout), ok;
arm(#task{status = sleeping, project_id = Id, id = TaskId}, O) ->
    {ok, P} = loom_store:get(loom_services:store(O), projects, Id),
    erlang:send_after(max(0, deadline(P, TaskId) - erlang:system_time(millisecond)), self(), sleep_due), ok;
arm(_, _) -> ok.

on_timeout(#task{project_id = Id, id = TaskId}, O) ->
    case loom_store:get(loom_services:store(O), projects, Id) of
        {ok, P} -> maps:get(on_timeout, loom_workflow:step(P, TaskId), fail);
        _ -> fail
    end.

action(P, #{step_id := Id, signal_name := Name, value := Value}) ->
    W = loom_workflow:metadata(P),
    Matches = [S || S = #{id := StepId, kind := wait, signal_name := Signal} <-
        maps:get(steps, maps:get(definition, W)), StepId =:= Id, Signal =:= Name],
    case Matches of
        [_] ->
            TaskId = maps:get(Id, maps:get(task_ids, W)),
            Limit = maps:get(max_output_bytes, maps:get(limits, maps:get(definition, W))),
            case {maps:get(TaskId, maps:get(statuses, W)) =:= waiting_signal,
                    erlang:system_time(millisecond) < deadline(P, TaskId),
                    iolist_size(json:encode(Value)) =< Limit} of
                {true, true, true} -> {ok, {signal, TaskId, Value}};
                {_, _, false} -> loom_workflow:error_result(output_limit_exceeded);
                {true, false, _} -> loom_workflow:error_result(wait_expired);
                _ -> loom_workflow:error_result(signal_not_waiting)
            end;
        _ -> loom_workflow:error_result(signal_not_waiting)
    end.
