%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Run scores: numbers that say how good a run's result was, for agents whose
%% runs can complete and still be wrong. Journaled code scores its own run (a
%% `score` journal entry, recorded once), and evaluators or people score a run
%% from outside, also after it finished (`score_run`). Each score has a name
%% (`helpfulness`, `thumbs`), a number, an optional comment and its source.
%%
%% A run keeps at most 64 scores; `score_id` deduplicates: the same ID with the
%% same content is the same score, with different content `idempotency_conflict`.
%% Every score also updates, in the same commit, its scope's aggregate for the
%% run's workflow, worker build and score name (count, sum, min, max), which
%% `summary` reads, and the worker build ramp the run belongs to when the ramp's
%% rollback rule judges this score (loom_worker_build:scored/5).
-module(loom_score).
-include_lib("loom_store/include/loom_store.hrl").
-export([score_run/3, summary/3, record/5, run_scores/2, projection/2]).

-define(MAX_PER_RUN, 64).
-define(MAX_AGGREGATES, 1000).

%% A run's scores, oldest first.
run_scores(Store, RunId) ->
    case loom_store:get(Store, capacity_controls, {run_scores, RunId}) of
        {ok, #capacity_control{data = #{scores := Scores}}} -> Scores;
        _ -> []
    end.

%% Inside the caller's transaction: record score `Score` (#{score_id, name,
%% value, comment, source}) for project P. {ok, Score, Notifications} (the
%% recorded one when the ID was used before) or an error result.
record(Store, Options, P, #{score_id := Id, name := Name, value := Value} = Score0, Now) ->
    Score = (maps:with([score_id, name, value, comment, source], Score0))#{recorded_at_unix_ms => Now},
    Scores = run_scores(Store, P#project.id),
    Same = maps:without([recorded_at_unix_ms], Score),
    case [S || #{score_id := I} = S <- Scores, I =:= Id] of
        [Old] ->
            case maps:without([recorded_at_unix_ms], Old) =:= Same of
                true -> {ok, Old, []};
                false -> loom_workflow:error_result(idempotency_conflict)
            end;
        [] when length(Scores) >= ?MAX_PER_RUN -> loom_workflow:error_result(score_limit_reached);
        [] ->
            ok = loom_store:put(Store, capacity_controls, #capacity_control{id = {run_scores, P#project.id},
                data = #{version => 1, scores => Scores ++ [Score]}}),
            W = loom_workflow:metadata(P),
            Scope = maps:get(scope, maps:get(context, W)),
            Workflow = maps:get(name, maps:get(definition, W)),
            Build = maps:get(worker_build, W, null),
            ok = aggregate(Store, Scope, {Workflow, Build, Name}, Value, Now),
            {Writes, Notes} = loom_worker_build:scored(Store, P, Name, Value, Options),
            [ok = loom_store:put(Store, Table, R) || {Table, R} <- Writes],
            {ok, Score, Notes}
    end.

aggregate(Store, Scope, Key, Value, Now) ->
    Id = {score_agg, Scope, Key},
    Next = case loom_store:get(Store, capacity_controls, Id) of
        {ok, #capacity_control{data = #{count := C, sum := S, min := Min, max := Max} = A}} ->
            A#{count => C + 1, sum => S + Value, min => min(Min, Value), max => max(Max, Value), last_at_unix_ms => Now};
        _ ->
            ok = index(Store, Scope, Key),
            #{version => 1, count => 1, sum => Value, min => Value, max => Value, last_at_unix_ms => Now}
    end,
    loom_store:put(Store, capacity_controls, #capacity_control{id = Id, data = Next}).

%% The scope's aggregate keys, for summary/3; beyond the bound new ones still
%% aggregate but are not listed.
index(Store, Scope, Key) ->
    Keys = indexed(Store, Scope),
    case length(Keys) < ?MAX_AGGREGATES andalso not lists:member(Key, Keys) of
        true -> loom_store:put(Store, capacity_controls, #capacity_control{id = {score_index, Scope},
            data = #{version => 1, keys => Keys ++ [Key]}});
        false -> ok
    end.

indexed(Store, Scope) ->
    case loom_store:get(Store, capacity_controls, {score_index, Scope}) of
        {ok, #capacity_control{data = #{keys := Keys}}} -> Keys;
        _ -> []
    end.

%% Score a run of the caller's scope from outside it (`score_run`), in any
%% status. Returns the score as recorded.
score_run(Instance, Context, Command) ->
    case loom_workflow:boundary(score_run, Context, Command) of
        ok ->
            loom_api:command(fun() ->
                Options = loom_instance:options(Instance),
                #{workflow_id := Run} = Command,
                case loom_workflow:lookup(Options, Context, Run) of
                    {ok, _} ->
                        case loom_authorization:check(Options, score_run, Context,
                                #{workflow_id => Run, name => maps:get(name, Command)}) of
                            ok ->
                                Store = loom_services:store(Options),
                                Source = #{actor_id => maps:get(id, maps:get(actor, Context))},
                                Result = loom_store:transaction(Store, fun() ->
                                    {ok, P} = loom_store:get(Store, projects, Run),
                                    record(Store, Options, P, Command#{source => Source}, loom_clock:now_ms())
                                end),
                                case Result of
                                    {ok, Score, Notes} ->
                                        loom_notify:nudge(Options, Notes),
                                        {ok, (public(Score))#{schema_version => 1, workflow_id => Run}};
                                    Error -> Error
                                end;
                            Error -> Error
                        end;
                    Error -> Error
                end
            end);
        Error -> Error
    end.

%% Averages of the caller's scope (`observe_scores`), per workflow, worker build
%% and score name, optionally only those of a `workflow`, `worker_build` or `name`.
summary(Instance, Context, Query) ->
    case loom_workflow:boundary(score_summary, Context, Query) of
        ok ->
            loom_api:call(fun() ->
                Options = loom_instance:options(Instance),
                case loom_authorization:check(Options, observe_scores, Context, maps:without([schema_version], Query)) of
                    ok ->
                        Store = loom_services:store(Options), Scope = maps:get(scope, Context),
                        Want = fun(K, V) -> case maps:find(K, Query) of {ok, X} -> X =:= V; error -> true end end,
                        Rows = [row(Workflow, Build, Name, A)
                            || {Workflow, Build, Name} = Key <- indexed(Store, Scope),
                               Want(workflow, Workflow), Want(worker_build, Build), Want(name, Name),
                               {ok, #capacity_control{data = A}} <- [loom_store:get(Store, capacity_controls,
                                   {score_agg, Scope, Key})]],
                        {ok, #{schema_version => 1, scores => Rows}};
                    Error -> Error
                end
            end);
        Error -> Error
    end.

row(Workflow, Build, Name, #{count := C, sum := S, min := Min, max := Max, last_at_unix_ms := At}) ->
    #{workflow => Workflow, worker_build => Build, name => Name, count => C, average => S / C,
      min => Min, max => Max, last_at_unix_ms => At}.

%% A run's scores, for its projection.
projection(Store, RunId) -> [public(S) || S <- run_scores(Store, RunId)].

public(Score) -> maps:with([score_id, name, value, comment, source, recorded_at_unix_ms], Score).
