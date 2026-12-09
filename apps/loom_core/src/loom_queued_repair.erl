%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Stores written by v0.2.0 can hold a queued attempt nothing will dispatch: a
%% pause that landed as a step was admitted gave the step a second attempt and
%% left the first queued for good (fixed in the scheduler's admission). Such an
%% attempt holds an outstanding-operation slot and keeps its run from ever
%% being cancelled. At each start the instance cancels every queued attempt
%% whose run or step has finished, or whose step has a later attempt. It was
%% never invoked (an attempt is marked running, with its intent, first), so
%% there is nothing to reconcile. Repeating the repair changes nothing.
%%
%% PostgreSQL also keeps, per attempt, whether it holds a slot as the rule was
%% when the attempt was written. Up to v0.2.0 an uncertain attempt inspection
%% found safe to repeat held its slot, kept for good once its run ended
%% (loom_store_accounting:held/1). Each start writes such an attempt again
%% unchanged, so its recorded slot follows the current rule.
-module(loom_queued_repair).
-include_lib("loom_store/include/loom_store.hrl").
-export([run/1]).

run(Options) ->
    Store = loom_services:store(Options),
    Runs = lists:usort([E#execution.project_id || E <- loom_store:held_attempts(Store, queued)]),
    case lists:sum([repair(Store, Id) || Id <- Runs]) of
        0 -> ok;
        N -> logger:notice("loom: cancelled ~b queued attempt(s) no step will dispatch", [N])
    end,
    case lists:sum([release(Store, E#execution.id) || E <- loom_store:held_attempts(Store, uncertain)]) of
        0 -> ok;
        R -> logger:notice("loom: released ~b outstanding slot(s) of attempts inspected as safe to repeat", [R])
    end.

release(Store, Id) ->
    loom_store:transaction(Store, fun() ->
        case loom_store:get(Store, executions, Id) of
            {ok, E = #execution{status = uncertain}} ->
                case loom_store_accounting:held(E) of
                    true -> 0;
                    false -> ok = loom_store:put(Store, executions, E), 1
                end;
            _ -> 0
        end
    end).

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
