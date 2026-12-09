%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Sagas: undo the work of a run that does not finish.
%%
%% An operation step may declare `compensate => #{operation, operation_version,
%% input, retry}`, and a journaled call may carry the same `compensate` value
%% (an in-code undo registered with the call it undoes). When a run ends
%% failed, cancelled or rejected, every such step or call that completed, or
%% whose outcome is uncertain, is a compensation unit. In the same commit as
%% that ending, the run records `compensation => #{workflow_id}` and an internal
%% `run_compensation` notification; its delivery starts the compensation run
%% (at least once, with a derived command ID, so redelivery starts it once).
%%
%% The compensation run has one operation step per unit, newest first, each
%% depending on the one before, so undo happens in reverse order and one undo
%% that keeps failing stops the rest (its failure alerts like any run). Each
%% undo step's input is
%%
%%   #{workflow_id, step_id, call, status, input, output, run_input}
%%
%% where `call` is the journal key (null for a step), `status` is `completed`
%% or `uncertain` (then `output` is null and the undo must tolerate work that
%% never happened), and `input` is the declared compensate input (for a step,
%% by default the step's own input). An undo whose operation may retry
%% automatically retries 10 times by default.
%%
%% An undo that outstanding capacity or the budget denies holds the compensation
%% run (admission_policy `suspend`): it waits, suspended, for a resume.
%%
%% A rewind of a compensated run runs the compensated steps (and what depends
%% on them) again instead of reusing their undone results, and never copies a
%% compensated journal call.
-module(loom_saga).
-include_lib("loom_store/include/loom_store.hrl").
-export([request/2, check_definition/2, on_finish/5, start/2, compensated_steps/2, command_id/1]).

-define(ENDINGS, [failed, cancelled, rejected]).
-define(DEFAULT_RETRY, #{max_attempts => 10, initial_delay_ms => 1000, backoff_factor => 2,
    max_delay_ms => 60000}).

%% A journal_begin `compensate` value (atom or binary keys), or error.
request(C, Options) when is_map(C) ->
    Get = fun(K) -> maps:get(K, C, maps:get(atom_to_binary(K), C, undefined)) end,
    Allowed = [operation, operation_version, input],
    Known = lists:all(fun(K) -> lists:member(K, Allowed ++ [atom_to_binary(A) || A <- Allowed]) end, maps:keys(C)),
    Op = Get(operation), Version = Get(operation_version),
    Input = case Get(input) of undefined -> null; I -> I end,
    case Known andalso id(Op) andalso id(Version) andalso
            loom_operations:find({Op, Version}, Options) =/= error of
        true ->
            case loom_protocol:digest(payload, #{schema_version => 1, value => Input}) of
                {ok, _} -> {ok, #{operation => Op, operation_version => Version, input => Input}};
                _ -> error
            end;
        false -> error
    end;
request(_, _) -> error.

id(V) -> is_binary(V) andalso byte_size(V) > 0 andalso byte_size(V) =< 128.

%% Submission-time check: every undo operation is registered, and a declared
%% undo retry is permitted for it. Walks child, map, spawn and failure-handler
%% definitions too.
check_definition(Definition, Options) ->
    case problems(Definition, loom_operations:all(Options)) of
        [] -> ok;
        [{Path, Reason} | _] -> {error, #{schema_version => 1, code => invalid_input, path => Path, reason => Reason}}
    end.

problems(Definition, Registry) ->
    Steps = maps:get(steps, Definition, []),
    [{[steps, Id, compensate], Reason} || #{id := Id, compensate := C} <- Steps, Reason <- problem(C, Registry)]
        ++ lists:append(
            [problems(D, Registry) || #{kind := Kind, definition := D} <- Steps, Kind =:= child orelse Kind =:= map] ++
            [problems(D, Registry) || #{spawn := #{definitions := Defs}} <- Steps, #{definition := D} <- Defs] ++
            [problems(H, Registry) || {ok, H} <- [maps:find(on_failure, Definition)]]).

problem(#{operation := Op, operation_version := V} = C, Registry) ->
    case maps:find({Op, V}, Registry) of
        error -> [{unknown_compensation_operation, Op, V}];
        {ok, Entry} ->
            case maps:find(retry, C) of
                error -> [];
                {ok, R} ->
                    [retry_effect_not_permitted || not loom_retry:eligible(Entry)]
                        ++ [invalid_retry_delay || not loom_retry:delay_bounds_valid(R)]
            end
    end.

%% Called by loom_workflow:save before the commit that ends a run. Writes are
%% the records committed with it, which take precedence over stored ones.
%% Returns the run to commit and the notifications to add.
on_finish(Prior, Updated, Writes, Revision, Options) ->
    W = loom_workflow:metadata(Updated),
    PriorStatus = case Prior of #project{status = S} -> S; _ -> none end,
    Ending = lists:member(Updated#project.status, ?ENDINGS)
        andalso not lists:member(PriorStatus, ?ENDINGS)
        andalso not maps:is_key(compensation, W),
    case Ending andalso units(loom_services:store(Options), Updated, Writes, Options) =/= [] of
        true ->
            Run = loom_workflow:id(maps:get(instance_id, Options), maps:get(scope, maps:get(context, W)),
                command_id(Updated#project.id)),
            Marked = Updated#project{planning_context = #{workflow =>
                W#{compensation => #{workflow_id => Run}}}},
            {Marked, [loom_notify:record(Marked, run_compensation, undefined, Revision, Options)]};
        false -> {Updated, []}
    end.

command_id(RunId) ->
    <<"compensate-", (binary:encode_hex(crypto:hash(sha256, term_to_binary(RunId)), lowercase))/binary>>.

%% Every compensation unit of the run, newest first.
units(Store, P, Writes, Options) ->
    W = loom_workflow:metadata(P),
    Id = P#project.id,
    Ids = maps:get(task_ids, W),
    Steps = maps:from_list([{maps:get(id, S), S} || S <- maps:get(steps, maps:get(definition, W))]),
    Statuses = maps:get(statuses, W, #{}),
    Tasks = maps:merge(
        maps:from_list([{T#task.id, T} || T <- loom_store:workflow_records(Store, tasks, Id)]),
        maps:from_list([{T#task.id, T} || {tasks, T = #task{project_id = Pid}} <- Writes, Pid =:= Id])),
    Executions = maps:values(maps:merge(
        maps:from_list([{E#execution.id, E} || E <- loom_store:workflow_records(Store, executions, Id)]),
        maps:from_list([{E#execution.id, E} || {executions, E = #execution{project_id = Pid}} <- Writes, Pid =:= Id]))),
    Finished = fun(TaskId) ->
        lists:max([0 | [F || #execution{task_id = T, finished_at = F} <- Executions, T =:= TaskId, is_integer(F)]])
    end,
    Run = maps:get(input, maps:get(submission, W)),
    Registry = loom_operations:all(Options),
    %% Finish times share milliseconds; a step after its dependencies is newer.
    Depth = depths(Steps),
    Unit = fun(StepId, Key, Status, Input, Output, Spec, At, Order) ->
        {{At, maps:get(StepId, Depth, 0), Order}, Spec, #{<<"workflow_id">> => Id, <<"step_id">> => StepId, <<"call">> => Key,
            <<"status">> => atom_to_binary(Status), <<"input">> => Input, <<"output">> => Output,
            <<"run_input">> => Run}}
    end,
    Units = lists:append([begin
        Step = maps:get(StepId, Steps),
        Status = maps:get(TaskId, Statuses, none),
        Own = case {Step, lists:member(Status, [completed, uncertain]), maps:find(TaskId, Tasks)} of
            {#{compensate := C}, true, {ok, T}} ->
                Output = case Status of completed -> loom_workflow:output(T); _ -> null end,
                [Unit(StepId, null, Status, maps:get(input, C, maps:get(input, Step, null)), Output,
                    maps:without([input], C), Finished(TaskId), {1, 0})];
            _ -> []
        end,
        Calls = case Step of
            #{kind := operation, operation := Op, operation_version := V} ->
                case maps:get(journaled, maps:get({Op, V}, Registry, #{}), false) of
                    true ->
                        [Unit(StepId, Key, S, maps:get(input, C, null),
                            case S of completed -> maps:get(result, D, null); _ -> null end,
                            maps:without([input], C), maps:get(finished_at_unix_ms, D, 0),
                            {0, maps:get(began_at_unix_ms, D, 0)})
                         || #journal_entry{id = {_, _, Key}, data = #{compensate := C, status := S} = D}
                                <- loom_store:journal_entries(Store, Id, TaskId),
                            lists:member(S, [completed, uncertain])];
                    false -> []
                end;
            _ -> []
        end,
        Calls ++ Own
    end || {StepId, TaskId} <- lists:sort(maps:to_list(Ids)), maps:is_key(StepId, Steps)]),
    [{Spec, Input} || {_, Spec, Input} <- lists:reverse(lists:sort(
        fun({K1, _, I1}, {K2, _, I2}) -> {K1, I1} =< {K2, I2} end, Units))].

%% Each step's depth in the dependency graph: 0 without dependencies.
depths(Steps) ->
    lists:foldl(fun(Id, Acc) -> element(2, depth(Id, Steps, Acc)) end, #{}, maps:keys(Steps)).
depth(Id, Steps, Acc) ->
    case maps:find(Id, Acc) of
        {ok, D} -> {D, Acc};
        error ->
            Deps = [Dep || Dep <- maps:get(dependencies, maps:get(Id, Steps, #{}), []), maps:is_key(Dep, Steps)],
            {Ds, Acc1} = lists:mapfoldl(fun(Dep, A) -> depth(Dep, Steps, A) end, Acc, Deps),
            D = case Ds of [] -> 0; _ -> 1 + lists:max(Ds) end,
            {D, Acc1#{Id => D}}
    end.

%% Delivery of `run_compensation`: start the compensation run as the run's owner.
start(#notification{project_id = Id}, Options) ->
    Store = loom_services:store(Options),
    case loom_store:get(Store, projects, Id) of
        {ok, P} ->
            case units(Store, P, [], Options) of
                [] -> {ok, #{}};
                Units ->
                    W = loom_workflow:metadata(P),
                    Command = #{schema_version => 1, command_id => command_id(Id), host_run_id => command_id(Id),
                        definition => definition(maps:get(definition, maps:get(submission, W)), Units, Options),
                        input => #{<<"compensates">> => #{<<"workflow_id">> => Id,
                            <<"status">> => atom_to_binary(P#project.status),
                            <<"host_run_id">> => maps:get(host_run_id, maps:get(submission, W))}}},
                    {loom_service, Registry, _} = maps:get(job_sup, Options),
                    case loom_control:submit_scheduled(Registry, Options#{compensates => Id},
                            maps:get(context, W), Command) of
                        {ok, #{workflow_id := Run}} -> {ok, #{receipt_ref => Run}};
                        {error, #{code := Code}} -> {error, Code}
                    end
            end;
        _ -> {error, run_not_found}
    end.

definition(Source, Units, Options) ->
    Registry = loom_operations:all(Options),
    {Steps, _} = lists:foldl(fun({Spec, Input}, {Acc, N}) ->
        #{operation := Op, operation_version := V} = Spec,
        Step0 = #{id => step_id(N, maps:get(<<"step_id">>, Input)), kind => operation,
            dependencies => case Acc of [] -> []; [#{id := Prev} | _] -> [Prev] end,
            operation => Op, operation_version => V, input => Input},
        Retry = case maps:find(retry, Spec) of
            {ok, R} -> R;
            error -> case loom_retry:eligible(maps:get({Op, V}, Registry, #{})) of
                true -> ?DEFAULT_RETRY;
                false -> none
            end
        end,
        Step = case Retry of none -> Step0; _ -> Step0#{retry => Retry} end,
        {[Step | Acc], N + 1}
    end, {[], 1}, Units),
    Limits = maps:get(limits, Source),
    Attempts = lists:max([maps:get(max_attempts, Limits) |
        [maps:get(max_attempts, R) || #{retry := R} <- Steps]]),
    Name = maps:get(name, Source),
    #{schema_version => 1,
        name => binary:part(<<Name/binary, ".compensation">>, 0, min(128, byte_size(Name) + 13)),
        description => <<"Undoes the completed work of a run that did not finish, newest first.">>,
        definition_version => maps:get(definition_version, Source),
        policy_version => maps:get(policy_version, Source),
        %% An undo denied by outstanding capacity or budget waits (the run is
        %% held for a resume) instead of failing: the denial is no answer from
        %% the undo, and a failed compensation would drop the work to undo.
        admission_policy => suspend,
        %% max_steps counts attempts: room for every undo to use all of its own.
        limits => Limits#{max_steps => min(1024, length(Steps) * Attempts), max_attempts => Attempts,
            max_duration_ms => max(maps:get(max_duration_ms, Limits), 86400000)},
        steps => lists:reverse(Steps)}.

step_id(N, StepId) ->
    Id = <<"undo-", (integer_to_binary(N))/binary, "-", StepId/binary>>,
    binary:part(Id, 0, min(128, byte_size(Id))).

%% For rewind: the source steps whose work a compensation of this run undid.
compensated_steps(P, Store) ->
    W = loom_workflow:metadata(P),
    case maps:is_key(compensation, W) of
        false -> [];
        true ->
            Roles = maps:get(loop_steps, W, #{}),
            Owner = fun(Expanded) -> maps:get(loop_id, maps:get(Expanded, Roles, #{}), Expanded) end,
            Steps = maps:from_list([{maps:get(id, S), S} || S <- maps:get(steps, maps:get(definition, W))]),
            Statuses = maps:get(statuses, W, #{}),
            Undone = fun(S) -> lists:member(S, [completed, uncertain]) end,
            %% Any recorded compensate entry counts, whatever the registry says now.
            lists:usort([Owner(StepId) || {StepId, TaskId} <- maps:to_list(maps:get(task_ids, W)),
                maps:is_key(StepId, Steps),
                (maps:is_key(compensate, maps:get(StepId, Steps)) andalso Undone(maps:get(TaskId, Statuses, none)))
                    orelse lists:any(fun(#journal_entry{data = D}) ->
                        maps:is_key(compensate, D) andalso Undone(maps:get(status, D, none))
                    end, loom_store:journal_entries(Store, P#project.id, TaskId))])
    end.
