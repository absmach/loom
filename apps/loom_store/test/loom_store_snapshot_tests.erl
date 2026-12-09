%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

-module(loom_store_snapshot_tests).
-include_lib("eunit/include/eunit.hrl").
-include("loom_store.hrl").
immutable_snapshot_test()->
    P=#project{id= <<"workflow">>,status=suspended,planning_context=#{workflow=>#{
        context=>#{scope=>#{tenant=><<"tenant">>}},created_at=>5}}},
    H=loom_store_snapshot:new([{projects,P}]),
    ?assertEqual({ok,P},loom_store:get(H,projects,<<"workflow">>)),
    ?assertEqual({error,not_found},loom_store:get(H,projects,<<"missing">>)),
    ?assertEqual({ok,[P]},loom_store:workflow_range(H,#{tenant=><<"tenant">>},0,10,1)),
    ?assertEqual({ok,[]},loom_store:workflow_range(H,#{tenant=><<"other">>},0,10,1)),
    ?assertException(error,function_clause,loom_store:put(H,projects,P#project{status=active})),
    ?assertException(error,function_clause,loom_store:delete(H,projects,<<"workflow">>)),
    ?assertException(error,function_clause,loom_store:next_event_id(H)),
    ?assertException(error,undef,loom_store:transaction(H,fun()->error(must_not_run) end)),
    ?assertEqual([P],loom_store:read_transaction(H,fun()->loom_store:list(H,projects) end)),
    ?assertException(error,{badmatch,false},loom_store_snapshot:new([{projects,P},{projects,P}])).
