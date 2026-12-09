%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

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
%%
%% With `journal => reuse` (the default) each journaled step that runs again
%% starts with a copy of its recorded calls, sleeps, waits and memory writes: a
%% call made again with the same key and input reuses its result, while a copy
%% whose input changed is dropped and the call runs fresh, instead of being a
%% divergence (loom_journal). Memory reads are not copied: they read afresh.
%% Failed calls, tokens, spawns, continuations and responses are not copied, as
%% they must run again or belong to the original run. `fresh` copies nothing.
%%
%% A run whose ending was compensated (loom_saga) had the work of its
%% compensated steps and calls undone: those steps and every step after them
%% run again, and no compensated call is copied.
%%
%% With `allow_active` the source may still be running: the new run is a fork
%% and both go on. Steps outside the rewound part are reused only once they
%% completed or were skipped; one that is running then refuses the fork
%% (step_still_running), so its work is never started twice unseen. Steps inside
%% the rewound part run in both runs, which is what a fork asks for. The fork
%% copies the calls recorded by the time it was made (`forked_at_unix_ms`), not
%% those the original records later. A suspended or cancelling run cannot fork.
-module(loom_rewind).
-include_lib("loom_store/include/loom_store.hrl").
-export([plan/4, plan/5, plan/6, seed/2, journal_writes/2]).

-define(FINISHED, [completed, failed, rejected, cancelled]).

%% {ok, #{step_id, rerun, reused, seed}} or a structured error.
plan(P, StepId, Journal, Store) -> plan(P, StepId, Journal, Store, []).

%% `Also` names more source steps that must run again, with what depends on
%% them (bad-deploy recovery: every step a bad worker build ran).
plan(P, StepId, Journal, Store, Also) -> plan(P, StepId, Journal, Store, Also, false).

%% `AllowActive`: fork a run that is still active.
plan(P, StepId, Journal, Store, Also, AllowActive) ->
    W = loom_workflow:metadata(P),
    Active = AllowActive =:= true andalso P#project.status =:= active,
    case lists:member(P#project.status, ?FINISHED) orelse Active of
        false -> loom_workflow:error_result(run_not_finished);
        true ->
            Source = maps:get(steps, maps:get(definition, maps:get(submission, W))),
            %% A loop's iteration (snapshots list each one) rewinds its whole loop.
            Target = maps:get(loop_id, maps:get(StepId, maps:get(loop_steps, W, #{}), #{}), StepId),
            case lists:any(fun(#{id := Id}) -> Id =:= Target end, Source) of
                false -> loom_workflow:error_result(unknown_step);
                true ->
                    case plan(P, W, Source, Target, Journal, Store, Also) of
                        {ok, Plan} when Active -> {ok, Plan#{forked_at_unix_ms => loom_clock:now_ms()}};
                        Planned -> Planned
                    end
            end
    end.

plan(P, W, Source, StepId, Journal, Store, Also) ->
    %% Work a compensation undid (loom_saga) runs again, with what depends on it.
    Known = [Id || #{id := Id} <- Source],
    Rerun = lists:foldl(fun(Undone, Acc) -> sets:union(Acc, descendants(Source, Undone)) end,
        descendants(Source, StepId),
        loom_saga:compensated_steps(P, Store) ++ [A || A <- Also, lists:member(A, Known)]),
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
    %% An active source's step that is running now (a finished run has none).
    Running = [Id || Id <- Uncertain, running(Members(Id), Ids, Tasks)],
    case {Uncertain, Running} of
        {_, [_ | _]} -> {error, #{code => step_still_running, steps => Running}};
        {[], []} ->
            Seed = maps:from_list([{E, seed_entry(P, maps:get(E, Tasks))} || Id <- Reused, E <- Members(Id)]),
            Rerun1 = [Id || #{id := Id} <- Source, not lists:member(Id, Reused)],
            %% Where each rerun step's recorded journal is, read when its tasks start.
            Copied = case Journal of
                reuse -> maps:from_list([{E, maps:get(E, Ids)} || Id <- Rerun1, E <- Members(Id)]);
                fresh -> #{}
            end,
            {ok, #{step_id => StepId, reused => Reused, rerun => Rerun1, seed => Seed,
                journal => Journal, journal_from => Copied}};
        _ -> {error, #{code => rewind_repeats_uncertain_effect, steps => Uncertain}}
    end.

running(Expanded, Ids, Tasks) ->
    lists:any(fun(E) ->
        case maps:find(E, Tasks) of
            {ok, #task{id = TaskId, status = S}} -> TaskId =:= maps:get(E, Ids) andalso lists:member(S, [running, ready]);
            error -> false
        end
    end, Expanded).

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

%% Copies of the original's recorded journal for the new run's rerun steps,
%% written with its tasks. A copy is marked `rewound` until this run uses it.
journal_writes(P, Store) ->
    W = loom_workflow:metadata(P),
    case {maps:get(rewind_journal, W, #{}), maps:get(rewound_from, W, null)} of
        {From, #{workflow_id := Original} = Origin} when map_size(From) > 0 ->
            AsOf = maps:get(forked_at_unix_ms, Origin, null),
            Ids = maps:get(task_ids, W),
            Compensated = case loom_store:get(Store, projects, Original) of
                {ok, O} -> maps:is_key(compensation, loom_workflow:metadata(O));
                _ -> false
            end,
            [{journal_entries, #journal_entry{id = {P#project.id, maps:get(Expanded, Ids), Key},
                data = (maps:without([last_reused_by, unresolved], D))#{rewound => true,
                    rewound_from => Original, reused_count => 0}}}
             || {Expanded, OriginalTask} <- maps:to_list(From),
                #journal_entry{id = {_, _, Key}, data = D} <- loom_store:journal_entries(Store, Original, OriginalTask),
                copied(D), recorded_by(D, AsOf), not (Compensated andalso maps:is_key(compensate, D))];
        _ -> []
    end.

%% Memory writes are copied too, so one repeated unchanged is reused (reads are
%% taken afresh, see loom_journal:memory_current/7). Children are started again
%% (spawn and join are not copied), so neither is a wait_any one of them answered:
%% it holds the result of the original's child.
copied(#{kind := wait, any := Branches, result := #{<<"name">> := Name}} = D) ->
    [B || B = #{kind := child, name := N} <- Branches, N =:= Name] =:= [] andalso copied(maps:remove(any, D));
copied(#{kind := Kind, status := Status}) ->
    lists:member(Kind, [call, sleep, wait, memory_put, memory_delete])
        andalso lists:member(Status, [completed, uncertain]);
copied(_) -> false.

%% A fork copies what the original had recorded when the fork was made.
recorded_by(_, null) -> true;
recorded_by(#{finished_at_unix_ms := F}, AsOf) when is_integer(F) -> F =< AsOf;
recorded_by(#{began_at_unix_ms := B}, AsOf) -> B =< AsOf.

%% Apply a planned seed to freshly built tasks of the new run.
seed(Tasks, Seed) when map_size(Seed) =:= 0 -> Tasks;
seed(Tasks, Seed) ->
    [case maps:find(T#task.title, Seed) of
        {ok, #{status := Status, history := History}} -> T#task{status = Status, execution_history = History};
        error -> T
    end || T <- Tasks].
