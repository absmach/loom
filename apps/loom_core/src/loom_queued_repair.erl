%% Stores written by v0.2.0 can hold a queued attempt nothing will dispatch: a
%% pause that landed as a step was admitted gave the step a second attempt and
%% left the first queued for good (fixed in the scheduler's admission). Such an
%% attempt holds an outstanding-operation slot and keeps its run from ever
%% being cancelled. At each start the instance cancels every queued attempt
%% whose run or step has finished, or whose step has a later attempt. It was
%% never invoked (an attempt is marked running, with its intent, first), so
%% there is nothing to reconcile. Repeating the repair changes nothing.
-module(loom_queued_repair).
-include_lib("loom_store/include/loom_store.hrl").
-export([run/1]).

run(Options) ->
    Store = loom_services:store(Options),
    Runs = lists:usort([E#execution.project_id || E <- loom_store:queued_held_attempts(Store)]),
    case lists:sum([repair(Store, Id) || Id <- Runs]) of
        0 -> ok;
        N -> logger:notice("loom: cancelled ~b queued attempt(s) no step will dispatch", [N])
    end.

repair(Store, Id) ->
    loom_store:transaction(Store, fun() ->
        case loom_store:get(Store, projects, Id) of
            %% Only a run the engine recorded: anything else is left as it is.
            {ok, P = #project{planning_context = #{workflow := _}}} ->
                Es = loom_store:workflow_records(Store, executions, Id),
                Tasks = loom_store:workflow_records(Store, tasks, Id),
                Now = loom_clock:now_ms(),
                Orphans = [E || E <- Es, orphan(E, P, Tasks, Es)],
                [ok = loom_store:put(Store, executions,
                    E#execution{status = cancelled, finished_at = Now, heartbeat_at = Now}) || E <- Orphans],
                length(Orphans);
            _ -> 0
        end
    end).

orphan(#execution{status = queued, task_id = Task, attempt = N, result = R}, P, Tasks, Es) ->
    not maps:is_key(intent, R) andalso
        (lists:member(P#project.status, [completed, failed, cancelled, rejected])
            orelse lists:any(fun(T) -> T#task.id =:= Task andalso loom_workflow:terminal(T#task.status) end, Tasks)
            orelse lists:any(fun(E) -> E#execution.task_id =:= Task andalso E#execution.attempt > N end, Es));
orphan(_, _, _, _) -> false.
