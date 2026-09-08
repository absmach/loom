%% Semantic checks for the versioned contracts, independent of persistence and
%% scheduling. Callers must first validate structural JSON Schema constraints.
%% These functions do not authorize, accept, dispatch or persist a plan/result.
-module(loom_contract).
-export([check_plan/1, check_delta/1, check_result/1, check_result/3,
         preview_delta/3, dependency_state/2]).

check_plan(Plan) -> checked(fun() -> plan(Plan) end).
check_delta(Delta) -> checked(fun() -> delta(Delta) end).
check_result(Result) -> checked(fun() -> result(Result) end).

checked(Fun) ->
    try Fun(), ok
    catch
        throw:{contract, Reason} -> {error, Reason};
        error:_ -> {error, invalid_contract_shape}
    end.

require(true, _) -> ok;
require(false, Reason) -> throw({contract, Reason}).
get(Key, Map) -> maps:get(Key, Map).
items(Key, Map) -> maps:get(Key, Map, []).
ids(Tasks) -> [get(<<"id">>, T) || T <- Tasks].
unique(Values, Reason) -> require(length(lists:usort(Values)) =:= length(Values), Reason).

plan(Plan) ->
    Tasks = get(<<"tasks">>, Plan),
    require(length(Tasks) > 0 andalso length(Tasks) =< 100, invalid_task_count),
    Ids = ids(Tasks),
    unique(Ids, duplicate_task_ids),
    Index = maps:from_list(lists:zip(Ids, Tasks)),
    lists:foreach(fun(T) -> task(T, Index) end, Tasks),
    %% Reuse bootstrap graph validation with the dependency IDs projected out.
    Graph = #{tasks => [#{id => get(<<"id">>, T), title => get(<<"title">>, T),
        description => get(<<"description">>, T),
        acceptance_criteria => get(<<"acceptance_criteria">>, T),
        dependencies => [get(<<"task_id">>, D) || D <- get(<<"dependencies">>, T)]}
        || T <- Tasks]},
    case loom_graph:validate_graph(Graph) of
        {ok, _} -> ok;
        {error, Reason} -> throw({contract, Reason})
    end,
    Superseded = lists:append([items(<<"supersedes">>, T) || T <- Tasks]),
    unique(Superseded, multiple_replacements_for_task),
    lists:foreach(fun(T) ->
        case lists:member(get(<<"id">>, T), Superseded) of
            true -> ok;
            false -> lists:foreach(fun(D) ->
                Source = get(<<"task_id">>, D),
                require(not lists:member(Source, Superseded), {dependency_on_superseded_task, Source})
            end, get(<<"dependencies">>, T))
        end
    end, Tasks),
    Required = get(<<"required_tasks">>, get(<<"completion">>, Plan)),
    unique(Required, duplicate_required_tasks),
    require(Required =/= [], no_required_tasks),
    lists:foreach(fun(Id) ->
        require(maps:is_key(Id, Index), {unknown_required_task, Id}),
        require(not lists:member(Id, Superseded), {superseded_required_task, Id}),
        require(not maps:get(<<"optional">>, maps:get(Id, Index), false), {optional_required_task, Id})
    end, Required),
    Mandatory = [get(<<"id">>, T) || T <- Tasks,
        not maps:get(<<"optional">>, T, false), not lists:member(get(<<"id">>, T), Superseded)],
    require(lists:sort(Required) =:= lists:sort(Mandatory), incomplete_required_tasks).

task(Task, Index) ->
    Id = get(<<"id">>, Task),
    Deps = get(<<"dependencies">>, Task),
    DepIds = [get(<<"task_id">>, D) || D <- Deps],
    unique(DepIds, {duplicate_dependencies, Id}),
    lists:foreach(fun(D) ->
        Source = get(<<"task_id">>, D),
        require(maps:is_key(Source, Index), {unknown_dependency, Source}),
        Schema = get(<<"result_schema">>, maps:get(Source, Index)),
        case maps:get(<<"when">>, D, <<"succeeded">>) of
            <<"review_accepted">> -> require(Schema =:= <<"review-result.v1">>, {predicate_schema_mismatch, Source});
            <<"tests_passed">> -> require(Schema =:= <<"test-result.v1">>, {predicate_schema_mismatch, Source});
            _ -> ok
        end
    end, Deps),
    Inputs = get(<<"inputs">>, Task),
    unique([get(<<"name">>, I) || I <- Inputs], {duplicate_input_names, Id}),
    unique([get(<<"name">>, O) || O <- get(<<"outputs">>, Task)], {duplicate_output_names, Id}),
    lists:foreach(fun(I) ->
        Source = get(<<"task_id">>, I),
        Name = get(<<"output">>, I),
        require(lists:member(Source, DepIds), {input_requires_dependency, Id, Source}),
        [Dependency] = [D || D <- Deps, get(<<"task_id">>, D) =:= Source],
        Predicate = maps:get(<<"when">>, Dependency, <<"succeeded">>),
        require(not lists:member(Predicate, [<<"failed">>, <<"cancelled">>]),
            {input_from_nonpublishing_result, Id, Source}),
        Outputs = get(<<"outputs">>, maps:get(Source, Index)),
        require(lists:any(fun(O) -> get(<<"name">>, O) =:= Name end, Outputs), {unknown_output, Source, Name})
    end, Inputs),
    lists:foreach(fun(Old) ->
        require(Old =/= Id andalso maps:is_key(Old, Index), {invalid_supersedes, Id, Old})
    end, items(<<"supersedes">>, Task)).

delta(Delta) ->
    Ops = get(<<"operations">>, Delta),
    require(Ops =/= [] andalso length(Ops) =< 100, invalid_operation_count),
    unique([target(Op) || Op <- Ops], duplicate_delta_targets).

target(#{<<"op">> := <<"remove">>, <<"task_id">> := Id}) -> Id;
target(Op) -> get(<<"id">>, get(<<"task">>, Op)).

%% Pure preview only: the future transactional service must repeat these checks
%% under the same database lock/version comparison as its write and outbox entry.
preview_delta(Plan, Delta, Context) ->
    try
        ok = ensure_ok(check_delta(Delta)),
        require(get(<<"tenant_id">>, Delta) =:= get(<<"tenant_id">>, Context), tenant_mismatch),
        require(get(<<"tenant_id">>, Plan) =:= get(<<"tenant_id">>, Context), tenant_mismatch),
        require(get(<<"job_id">>, Delta) =:= get(<<"job_id">>, Context), job_mismatch),
        Revision = get(<<"revision">>, Context),
        require(get(<<"expected_revision">>, Delta) =:= Revision, {revision_conflict, Revision}),
        require(lists:member(get(<<"status">>, Context),
            [<<"created">>, <<"running">>, <<"paused">>, <<"waiting_attention">>]), terminal_job),
        lists:foreach(fun(Op) ->
            case get(<<"op">>, Op) of
                <<"add">> -> ok;
                _ -> protect_descendants(target(Op), get(<<"tasks">>, Plan), Context)
            end
        end, get(<<"operations">>, Delta)),
        Tasks = lists:foldl(fun(Op, Acc) -> mutate(Op, Acc, Context) end,
            get(<<"tasks">>, Plan), get(<<"operations">>, Delta)),
        Candidate = Plan#{<<"tasks">> => Tasks,
            <<"completion">> => maps:get(<<"completion">>, Delta, get(<<"completion">>, Plan))},
        ok = ensure_ok(check_plan(Candidate)),
        {ok, #{plan => Candidate, revision => Revision + 1}}
    catch
        throw:{contract, Reason} -> {error, Reason};
        error:_ -> {error, invalid_contract_shape}
    end.

ensure_ok(ok) -> ok;
ensure_ok({error, Reason}) -> throw({contract, Reason}).

mutate(Op, Tasks, Context) ->
    Id = target(Op),
    Exists = lists:member(Id, ids(Tasks)),
    case get(<<"op">>, Op) of
        <<"add">> ->
            require(not Exists andalso not maps:is_key(Id, get(<<"task_states">>, Context)),
                {task_already_exists, Id}),
            New = get(<<"task">>, Op),
            check_supersession(New, Context),
            Tasks ++ [New];
        Action when Action =:= <<"replace">>; Action =:= <<"remove">> ->
            require(Exists, {unknown_task, Id}),
            State = maps:get(Id, get(<<"task_states">>, Context), undefined),
            require(lists:member(State, [<<"created">>, <<"blocked">>, <<"ready">>]), {immutable_task, Id}),
            case Action of
                <<"remove">> -> [T || T <- Tasks, get(<<"id">>, T) =/= Id];
                <<"replace">> ->
                    New = get(<<"task">>, Op),
                    check_supersession(New, Context),
                    [case get(<<"id">>, T) of Id -> New; _ -> T end || T <- Tasks]
            end
    end.

protect_descendants(Id, Tasks, Context) ->
    Descendants = descendants([Id], Tasks, []),
    States = get(<<"task_states">>, Context),
    lists:foreach(fun(Child) ->
        require(lists:member(maps:get(Child, States, undefined),
            [<<"created">>, <<"blocked">>, <<"ready">>]), {immutable_descendant, Child})
    end, Descendants).

descendants([], _Tasks, Seen) -> Seen;
descendants(Frontier, Tasks, Seen) ->
    Next = lists:usort([get(<<"id">>, T) || T <- Tasks,
        not lists:member(get(<<"id">>, T), Seen),
        lists:any(fun(D) -> lists:member(get(<<"task_id">>, D), Frontier) end,
            get(<<"dependencies">>, T))]),
    descendants(Next, Tasks, lists:usort(Next ++ Seen)).

check_supersession(Task, Context) ->
    lists:foreach(fun(Old) ->
        State = maps:get(Old, get(<<"task_states">>, Context), undefined),
        require(lists:member(State, [<<"completed">>, <<"failed">>, <<"cancelled">>]),
            {supersedes_requires_terminal_task, Old})
    end, items(<<"supersedes">>, Task)).

result(Result) ->
    Artifacts = get(<<"artifacts">>, Result),
    unique([get(<<"artifact_id">>, A) || A <- Artifacts], duplicate_artifact_ids),
    unique([get(<<"name">>, A) || A <- Artifacts], duplicate_artifact_names),
    lists:foreach(fun(A) -> correlation(A, Result,
        [<<"tenant_id">>, <<"job_id">>, <<"task_id">>, <<"execution_id">>, <<"task_revision">>]) end, Artifacts),
    case {get(<<"status">>, Result), get(<<"result_schema">>, Result)} of
        {<<"succeeded">>, <<"test-result.v1">>} ->
            Tests = get(<<"result">>, Result),
            require((get(<<"verdict">>, Tests) =:= <<"passed">>) =:= (get(<<"failed">>, Tests) =:= 0), inconsistent_test_verdict);
        {<<"cancelled">>, _} ->
            require(get(<<"classification">>, get(<<"error">>, Result)) =:= <<"cancelled">>, invalid_cancellation_error);
        _ -> ok
    end.

correlation(Value, Expected, Keys) ->
    lists:foreach(fun(K) -> require(get(K, Value) =:= get(K, Expected), {correlation_mismatch, K}) end, Keys).

check_result(Result, ExpectedExecution, Task) -> checked(fun() ->
    result(Result),
    correlation(Result, ExpectedExecution, [<<"tenant_id">>, <<"job_id">>, <<"task_id">>,
        <<"execution_id">>, <<"task_revision">>, <<"attempt">>, <<"fence_token">>]),
    require(get(<<"task_id">>, Result) =:= get(<<"id">>, Task), task_mismatch),
    require(get(<<"result_schema">>, Result) =:= get(<<"result_schema">>, Task), result_schema_mismatch),
    case get(<<"status">>, Result) of
        <<"succeeded">> ->
            Expected = lists:sort([{get(<<"name">>, O), get(<<"type">>, O)} || O <- get(<<"outputs">>, Task)]),
            Actual = lists:sort([{get(<<"name">>, A), get(<<"type">>, A)} || A <- get(<<"artifacts">>, Result)]),
            require(Expected =:= Actual, output_contract_mismatch);
        _ -> ok
    end
end).

%% Result must already pass schema + check_result and refer to the current,
%% accepted producer attempt. Unknown/active physical state remains waiting.
%% Artifact availability is a separate condition even when this says eligible.
dependency_state(Dependency, Result) ->
    case maps:get(<<"status">>, Result, undefined) of
        State when State =:= <<"succeeded">>; State =:= <<"failed">>; State =:= <<"cancelled">> ->
            Predicate = maps:get(<<"when">>, Dependency, <<"succeeded">>),
            Eligible = case Predicate of
                <<"completed">> -> State =:= <<"succeeded">>;
                <<"failed">> -> State =:= <<"failed">>;
                <<"cancelled">> -> State =:= <<"cancelled">>;
                <<"review_accepted">> -> accepted(Result, <<"review-result.v1">>, <<"accept">>);
                <<"tests_passed">> -> accepted(Result, <<"test-result.v1">>, <<"passed">>);
                <<"succeeded">> -> case maps:get(<<"result_schema">>, Result, undefined) of
                    <<"review-result.v1">> -> accepted(Result, <<"review-result.v1">>, <<"accept">>);
                    <<"test-result.v1">> -> accepted(Result, <<"test-result.v1">>, <<"passed">>);
                    _ -> State =:= <<"succeeded">>
                end;
                _ -> false
            end,
            case Eligible of true -> eligible; false -> unsatisfied end;
        _ -> waiting
    end.

accepted(Result, Schema, Verdict) ->
    maps:get(<<"status">>, Result, undefined) =:= <<"succeeded">> andalso
    maps:get(<<"result_schema">>, Result, undefined) =:= Schema andalso
    maps:get(<<"verdict">>, maps:get(<<"result">>, Result, #{}), undefined) =:= Verdict.
