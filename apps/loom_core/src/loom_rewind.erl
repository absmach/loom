%% Rewind: run a finished run's definition again as a new run that starts at a
%% chosen step. The chosen step and every step after it run again; every other
%% step that completed or was skipped keeps its recorded result, so its work is
%% not repeated. The original run and its history are never changed.
%%
%% A step outside the rewound part has only unchanged steps before it, so its
%% recorded output (or skip decision) is still exactly what it would compute.
%% Two exceptions run or wait again instead of being reused:
%% - a gate after which some step runs again asks for a new decision, because an
%%   approval covers the work it was given for, not a second execution of it;
%% - a step that did not complete runs again, unless its effect is uncertain:
%%   then the rewind is refused (rewind from that step to repeat it explicitly).
-module(loom_rewind).
-include_lib("loom_store/include/loom_store.hrl").
-export([plan/3, seed/2]).

-define(FINISHED, [completed, failed, rejected, cancelled]).

%% {ok, #{step_id, rerun, reused, seed}} or a structured error.
plan(P, StepId, Store) ->
    W = loom_workflow:metadata(P),
    case lists:member(P#project.status, ?FINISHED) of
        false -> loom_workflow:error_result(run_not_finished);
        true ->
            Source = maps:get(steps, maps:get(definition, maps:get(submission, W))),
            case lists:any(fun(#{id := Id}) -> Id =:= StepId end, Source) of
                false -> loom_workflow:error_result(unknown_step);
                true -> plan(P, W, Source, StepId, Store)
            end
    end.

plan(P, W, Source, StepId, Store) ->
    Rerun = descendants(Source, StepId),
    %% Expanded tasks (loop iterations) belong to their source step.
    Roles = maps:get(loop_steps, W, #{}),
    Owner = fun(Expanded) -> maps:get(loop_id, maps:get(Expanded, Roles, #{}), Expanded) end,
    Ids = maps:get(task_ids, W),
    ById = maps:from_list([{T#task.id, T} || T <- loom_store:workflow_records(Store, tasks, P#project.id)]),
    Tasks = maps:from_list([{Expanded, T} || {Expanded, TaskId} <- maps:to_list(Ids), {ok, T} <- [maps:find(TaskId, ById)]]),
    Kinds = maps:from_list([{Id, Kind} || #{id := Id, kind := Kind} <- Source]),
    Outside = [S || S = #{id := Id} <- Source, not sets:is_element(Id, Rerun)],
    %% A gate with a rerun step after it asks again.
    Reasked = [Id || #{id := Id} <- Outside, maps:get(Id, Kinds) =:= gate,
        not sets:is_disjoint(descendants(Source, Id), Rerun)],
    Candidates = [Id || #{id := Id} <- Outside, not lists:member(Id, Reasked)],
    Members = fun(Id) -> [E || E <- maps:keys(Ids), Owner(E) =:= Id] end,
    Settled = fun(Id) -> lists:all(fun(E) -> case maps:find(E, Tasks) of
        {ok, #task{status = S}} -> S =:= completed orelse S =:= skipped;
        error -> false
    end end, Members(Id)) end,
    Reused = [Id || Id <- Candidates, Settled(Id)],
    Repeated = [Id || #{id := Id} <- Outside, not lists:member(Id, Reused)],
    Executions = loom_store:workflow_records(Store, executions, P#project.id),
    Uncertain = [Id || Id <- Repeated, uncertain(Members(Id), Ids, Tasks, Executions)],
    case Uncertain of
        [] ->
            Seed = maps:from_list([{E, seed_entry(P, maps:get(E, Tasks))} || Id <- Reused, E <- Members(Id)]),
            {ok, #{step_id => StepId, reused => Reused,
                rerun => [Id || #{id := Id} <- Source, not lists:member(Id, Reused)], seed => Seed}};
        _ -> {error, #{code => rewind_repeats_uncertain_effect, steps => Uncertain}}
    end.

%% The step and every step that depends on it, directly or not.
descendants(Source, StepId) -> descendants(Source, [StepId], sets:new([{version, 2}])).
descendants(_, [], Seen) -> Seen;
descendants(Source, [Id | Rest], Seen) ->
    case sets:is_element(Id, Seen) of
        true -> descendants(Source, Rest, Seen);
        false ->
            Next = [C || #{id := C, dependencies := Deps} <- Source, lists:member(Id, Deps)],
            descendants(Source, Next ++ Rest, sets:add_element(Id, Seen))
    end.

uncertain(Expanded, Ids, Tasks, Executions) ->
    lists:any(fun(E) ->
        TaskId = maps:get(E, Ids),
        case maps:find(E, Tasks) of {ok, #task{status = uncertain}} -> true; _ -> false end
            orelse lists:any(fun(X) -> X#execution.task_id =:= TaskId andalso
                lists:member(X#execution.status, [uncertain, running]) end, Executions)
    end, Expanded).

%% The recorded status and history; the first entry names where it came from, so
%% the latest entry (which holds the output) stays last.
seed_entry(P, #task{id = TaskId, status = Status, execution_history = History}) ->
    #{status => Status, history => [#{reused_from => #{workflow_id => P#project.id, task_id => TaskId}} | History]}.

%% Apply a planned seed to freshly built tasks of the new run.
seed(Tasks, Seed) when map_size(Seed) =:= 0 -> Tasks;
seed(Tasks, Seed) ->
    [case maps:find(T#task.title, Seed) of
        {ok, #{status := Status, history := History}} -> T#task{status = Status, execution_history = History};
        error -> T
    end || T <- Tasks].
