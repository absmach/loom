%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

-module(loom_store_generic_tests).
-include_lib("eunit/include/eunit.hrl").
-include("loom_store.hrl").

index_checks(Store) ->
    Scope = #{tenant => <<"a">>},
    A = indexed_project(<<"a">>, Scope, 10), B = indexed_project(<<"b">>, Scope, 10),
    C = indexed_project(<<"c">>, Scope, 20),
    [ok = loom_store:put(Store, projects, P) || P <- [A, B, C,
        indexed_project(<<"foreign">>, #{tenant => <<"b">>}, 15)]],
    ?assertEqual({ok, [C, B, A]}, loom_store:workflow_range(Store, Scope, 10, 21, 3)),
    ?assertEqual({error, query_limit_exceeded}, loom_store:workflow_range(Store, Scope, 10, 21, 2)),
    ?assertEqual({ok, [B, A]}, loom_store:workflow_range(Store, Scope, 10, 20, 2)),
    ?assertEqual({ok, []}, loom_store:workflow_range(Store, Scope, 11, 20, 1)),
    ?assertException(error, _, loom_store:transaction(Store, fun() ->
        loom_store:put(Store, projects, indexed_project(<<"a">>, Scope, 30)),
        loom_store:delete(Store, projects, <<"c">>), error(rollback_index)
    end)),
    ?assertEqual({ok, [C, B, A]}, loom_store:workflow_range(Store, Scope, 10, 21, 3)),
    Moved = indexed_project(<<"a">>, #{tenant => <<"b">>}, 30),
    ok = loom_store:put(Store, projects, Moved),
    ok = loom_store:put(Store, projects, B#project{status = failed}),
    ok = loom_store:delete(Store, projects, <<"c">>),
    ?assertEqual({ok, [B#project{status = failed}]}, loom_store:workflow_range(Store, Scope, 0, 99, 1)),
    ?assertEqual({ok, [Moved]}, loom_store:workflow_range(Store, #{tenant => <<"b">>}, 30, 31, 1)).
indexed_project(Id, Scope, Time) -> #project{id = Id, status = completed,
    planning_context = #{workflow => #{created_at => Time, context => #{scope => Scope}}}}.

execution_index_checks(Store) ->
    A = #execution{id = <<"one">>, project_id = <<"a">>, status = queued},
    B = #execution{id = <<"two">>, project_id = <<"a">>, status = uncertain},
    C = #execution{id = <<"three">>, project_id = <<"b">>, status = completed},
    Foreign = #execution{id = <<"private">>, project_id = <<"other">>},
    [ok = loom_store:put(Store, executions, E) || E <- [A, B, C, Foreign]],
    ?assertEqual({ok, [A, B, C]}, loom_store:workflow_executions(Store, [<<"b">>, <<"a">>, <<"a">>], 3)),
    ?assertEqual({error, query_limit_exceeded}, loom_store:workflow_executions(Store, [<<"a">>, <<"b">>], 2)),
    ?assertEqual({ok, [C]}, loom_store:workflow_executions(Store, [<<"b">>], 1)),
    ?assertEqual({ok, []}, loom_store:workflow_executions(Store, [<<"missing">>], 1)),
    ?assertException(error, _, loom_store:transaction(Store, fun() ->
        loom_store:put(Store, executions, A#execution{project_id = <<"b">>}),
        loom_store:delete(Store, executions, B#execution.id), error(rollback_execution_index)
    end)),
    ?assertEqual({ok, [A, B]}, loom_store:workflow_executions(Store, [<<"a">>], 2)),
    Moved = A#execution{project_id = <<"b">>, status = completed},
    ok = loom_store:put(Store, executions, Moved),
    ok = loom_store:put(Store, executions, C#execution{status = uncertain}),
    ok = loom_store:delete(Store, executions, B#execution.id),
    ?assertEqual({ok, []}, loom_store:workflow_executions(Store, [<<"a">>], 1)),
    ?assertEqual({ok, [Moved, C#execution{status = uncertain}]}, loom_store:workflow_executions(Store, [<<"b">>], 2)).

finish_index_checks(Store) ->
    Scope = #{tenant => <<"a">>},
    A = finished_project(<<"a">>, Scope, completed, 10),
    B = finished_project(<<"b">>, Scope, completed, 20),
    Unknown = finished_project(<<"unknown">>, Scope, completed, null),
    [ok = loom_store:put(Store, projects, P) || P <- [A, B, Unknown,
        finished_project(<<"foreign">>, #{tenant => <<"b">>}, completed, 10),
        finished_project(<<"suspended">>, Scope, suspended, 10)]],
    ?assertEqual({ok, [A, B, Unknown]}, loom_store:workflow_finishes(Store, Scope, [completed], 10, 21, 3)),
    ?assertEqual({ok, [A, Unknown]}, loom_store:workflow_finishes(Store, Scope, [completed], 10, 20, 2)),
    ?assertEqual({error, query_limit_exceeded}, loom_store:workflow_finishes(Store, Scope, [completed], 10, 21, 2)),
    ?assertEqual({ok, [Unknown]}, loom_store:workflow_finishes(Store, Scope, [completed], 21, 22, 1)),
    ?assertException(error, _, loom_store:transaction(Store, fun() ->
        loom_store:put(Store, projects, finished_project(<<"a">>, Scope, failed, 30)),
        loom_store:delete(Store, projects, B#project.id), error(rollback_finish_index)
    end)),
    ?assertEqual({ok, [A, B, Unknown]}, loom_store:workflow_finishes(Store, Scope, [completed], 10, 21, 3)),
    Moved = finished_project(<<"a">>, #{tenant => <<"b">>}, failed, 30),
    ok = loom_store:put(Store, projects, Moved),
    ok = loom_store:put(Store, projects, finished_project(<<"unknown">>, Scope, active, undefined)),
    ok = loom_store:delete(Store, projects, B#project.id),
    ?assertEqual({ok, []}, loom_store:workflow_finishes(Store, Scope, [completed], 0, 99, 1)),
    ?assertEqual({ok, [Moved]}, loom_store:workflow_finishes(Store, #{tenant => <<"b">>}, [failed], 30, 31, 1)).
finished_project(Id, Scope, Status, Time) ->
    #project{id = Id, status = Status,
        planning_context = #{workflow => #{created_at => 1, finished_at => Time, context => #{scope => Scope}}}}.

ets_isolation_test() ->
    {ok, A} = loom_store:open(<<"one">>, ets),
    {ok, B} = loom_store:open(<<"two">>, ets),
    P = #project{id = <<"run">>},
    ok = loom_store:put(A, projects, P),
    ?assertEqual({ok, P}, loom_store:get(A, projects, <<"run">>)),
    ?assertEqual({error, not_found}, loom_store:get(B, projects, <<"run">>)),
    ?assertError({badkey, merges}, loom_store:list(A, merges)).


ephemeral_indexes_test() ->
    {ok, A} = loom_store:open(<<"workflow-index">>, ets), index_checks(A),
    {ok, B} = loom_store:open(<<"execution-index">>, ets), execution_index_checks(B),
    {ok, C} = loom_store:open(<<"finish-index">>, ets), finish_index_checks(C).

explicit_storage_test() ->
    ?assertEqual({error, explicit_storage_required}, loom_store:open(<<"missing">>)),
    ?assertEqual({error, invalid_storage_mode}, loom_store:open(<<"legacy">>, mnesia)).
