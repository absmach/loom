%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Bad-deploy recovery reads (loom_store:build_runs/6, build_children/3,
%% existing_runs/2) answer the same on every store. postgres/1 runs from
%% loom_pg_store_tests.
-module(loom_store_builds_tests).
-include_lib("eunit/include/eunit.hrl").
-include("loom_store.hrl").
-export([postgres/1]).

memory_test() -> {ok, H} = loom_store:open(<<"builds-memory">>, ets), builds(H).

postgres(Pool) ->
    {ok, H} = loom_store_pg:open(<<"builds-sql">>, Pool),
    try
        builds(H),
        %% No run or attempt is decoded.
        {loom_store_pg, #{instance := I}} = H,
        Runs = all(H, <<"v1">>, first, 10),
        ok = loom_store:transaction(H, fun() ->
            {ok, _} = loom_pg_tx:query(H, "UPDATE loom.workflows SET payload='poison' WHERE instance_id=$1", [I]),
            {ok, _} = loom_pg_tx:query(H, "UPDATE loom.attempts SET payload='poison' WHERE instance_id=$1", [I]), ok
        end),
        ?assertEqual(Runs, all(H, <<"v1">>, first, 10)),
        ?assertEqual([<<"mid">>], loom_store:build_children(H, <<"tree">>, <<"v1">>))
    after loom_store_pg:close(H) end.

%% The migration's build, read from tagged JSON, equals the one written with
%% each record.
backfill_test() ->
    lists:foreach(fun(R) ->
        E = #execution{id = <<"e">>, project_id = <<"w">>, status = completed, result = R},
        ?assertEqual(loom_pg_records:claimed_build(E), loom_pg_builds_v20:inline(loom_pg_records:encode(E)))
    end, [#{}, #{worker_build => <<"pin">>}, #{remote_worker => #{state => queued}},
        #{remote_worker => #{worker_build => null}}, #{remote_worker => #{worker_build => <<"v1">>}},
        #{worker_build => <<"pin">>, remote_worker => #{worker_build => <<"v", 0, 255>>, state => started}}]).

scope() -> #{application => <<"app">>, tenant => <<"t">>, resource => <<"builds">>}.

run(Id, Status, Created, Extra) -> run(Id, Status, Created, Extra, scope()).
run(Id, Status, Created, Extra, Scope) ->
    #project{id = Id, status = Status, planning_context = #{workflow => Extra#{
        context => #{scope => Scope}, definition => #{name => Id}, created_at => Created, revision => 1}}}.

attempt(Id, Run, Build) ->
    #execution{id = Id, project_id = Run, attempt = 1, status = completed,
        result = #{remote_worker => #{state => completed, worker_build => Build}}}.

all(H, Build, After, Limit) ->
    loom_store:build_runs(H, scope(), Build, [completed, failed], After, Limit).

builds(H) ->
    Other = (scope())#{resource => <<"elsewhere">>},
    [ok = loom_store:put(H, projects, P) || P <- [
        run(<<"old">>, failed, 10, #{}), run(<<"new">>, completed, 20, #{}),
        run(<<"tree">>, failed, 15, #{}), run(<<"mid">>, failed, 30, #{orchestrated_parent => <<"tree">>}),
        run(<<"leaf">>, failed, 31, #{orchestrated_parent => <<"mid">>}),
        run(<<"good">>, completed, 32, #{orchestrated_parent => <<"tree">>}),
        run(<<"live">>, active, 40, #{}), run(<<"archived">>, failed, 41, #{archive_digest => <<"h">>}),
        run(<<"untouched">>, failed, 42, #{}), run(<<"elsewhere">>, failed, 43, #{}, Other)]],
    [ok = loom_store:put(H, executions, E) || E <- [
        attempt(<<"e1">>, <<"old">>, <<"v1">>), attempt(<<"e2">>, <<"new">>, <<"v1">>),
        attempt(<<"e3">>, <<"new">>, <<"v1">>), attempt(<<"e4">>, <<"leaf">>, <<"v1">>),
        attempt(<<"e5">>, <<"good">>, <<"v2">>), attempt(<<"e6">>, <<"live">>, <<"v1">>),
        attempt(<<"e7">>, <<"archived">>, <<"v1">>), attempt(<<"e8">>, <<"untouched">>, null),
        attempt(<<"e9">>, <<"elsewhere">>, <<"v1">>)]],
    %% Top runs only, each once, newest first.
    ?assertEqual([{20, <<"new">>}, {15, <<"tree">>}, {10, <<"old">>}], all(H, <<"v1">>, first, 10)),
    ?assertEqual([{20, <<"new">>}, {15, <<"tree">>}], all(H, <<"v1">>, first, 2)),
    ?assertEqual([{10, <<"old">>}], all(H, <<"v1">>, {15, <<"tree">>}, 2)),
    ?assertEqual([{15, <<"tree">>}, {10, <<"old">>}], loom_store:build_runs(H, scope(), <<"v1">>, [failed], first, 10)),
    ?assertEqual([{15, <<"tree">>}], all(H, <<"v2">>, first, 10)),
    ?assertEqual([], all(H, <<"v3">>, first, 10)),
    ?assertEqual([<<"mid">>], loom_store:build_children(H, <<"tree">>, <<"v1">>)),
    ?assertEqual([<<"good">>], loom_store:build_children(H, <<"tree">>, <<"v2">>)),
    ?assertEqual([<<"leaf">>], loom_store:build_children(H, <<"mid">>, <<"v1">>)),
    ?assertEqual([], loom_store:build_children(H, <<"old">>, <<"v1">>)),
    ?assertEqual([<<"new">>, <<"old">>], loom_store:existing_runs(H, [<<"old">>, <<"none">>, <<"new">>, <<"old">>])),
    ok.
