%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

-module(loom_query_projection_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("loom_store/include/loom_store.hrl").

summary_parity_test() ->
    W=#{instance_id=><<"i">>,context=>#{scope=>#{application=><<"a">>,tenant=><<"t">>,resource=><<"r">>},actor=>private_actor},
        submission=>#{host_run_id=><<"host">>,input=>binary:copy(<<"secret">>,1000)},
        definition=>#{name=><<"fixture">>,definition_version=><<"1">>,policy_version=><<"1">>,
            steps=>[#{id=><<"s">>,kind=>operation,operation=><<"op">>,operation_version=><<"1">>,input=>private_input}]},
        revision=>7,created_at=>10,finished_at=>30,updated_at=>30,deadline=>100,
        task_ids=>#{<<"s">>=><<"task">>},statuses=>#{<<"task">>=>completed},commands=>#{<<"c">>=>private_receipt}},
    P=#project{id= <<"w">>,status=completed,planning_context=#{workflow=>W}},
    Small=loom_store_query:decode(loom_store_query:encode(P)),
    ?assertEqual(loom_workflow:summary(P),loom_workflow:summary(Small)),
    ?assertEqual(loom_history:summary(P),loom_history:summary(Small)),
    ?assertEqual(loom_history:project([loom_history:summary(P)],#{from_unix_ms=>0,before_unix_ms=>100,bucket_ms=>10},100),
        loom_history:project([loom_history:summary(Small)],#{from_unix_ms=>0,before_unix_ms=>100,bucket_ms=>10},100)),
    SW=loom_workflow:metadata(Small),
    ?assertNot(maps:is_key(commands,SW)),
    ?assertNot(maps:is_key(input,maps:get(submission,SW))),
    ?assertEqual(maps:get(statuses,W),maps:get(statuses,SW)),
    Session=#{namespace=><<"support">>,id=><<"conversation">>},
    Linked=W#{submission=>(maps:get(submission,W))#{session=>Session}},
    LP=P#project{planning_context=#{workflow=>Linked}},
    LSmall=loom_store_query:decode(loom_store_query:encode(LP)),
    ?assertEqual(loom_workflow:summary(LP),loom_workflow:summary(LSmall)),
    ?assertEqual(Session,maps:get(session,maps:get(submission,loom_workflow:metadata(LSmall)))),
    %% Every later summary field survives the compact collection row: tags, the
    %% pinned worker build, a hold's expiry and the links to other runs.
    Link=#{workflow_id=><<"other">>},
    Rich=W#{submission=>(maps:get(submission,W))#{tags=>[<<"vip">>],ttl_ms=>50},
        worker_build=><<"v1">>,hold=>#{status=>expired,private=>x},continued_from=><<"c">>,
        handles_failure_of=><<"f">>,compensates=><<"s">>,compensation=>Link,replayed_from=><<"r">>,
        rewound_from=><<"rw">>,schedule=>#{schedule_id=><<"nightly">>},called_by=>Link},
    RP=P#project{planning_context=#{workflow=>Rich}},
    RSmall=loom_store_query:decode(loom_store_query:encode(RP)),
    ?assertEqual(loom_workflow:summary(RP),loom_workflow:summary(RSmall)),
    ?assertMatch(#{tags:=[<<"vip">>],worker_build:=<<"v1">>,expired:=true,compensation:=Link},
        loom_workflow:summary(RSmall)),
    ?assertNot(maps:is_key(input,maps:get(submission,loom_workflow:metadata(RSmall)))).

accounting_parity_test() ->
    lists:foreach(fun({Original,_,_})->
        R=Original#execution.result,
        Enriched=case maps:find(budget,R) of
            {ok,B}->R#{budget=>B#{limit_microunits=>100,workflow_limit_microunits=>100}};
            error->R
        end,
        E=Original#execution{output=binary:copy(<<"private">>,1000),result=Enriched},
        Small=loom_store_query:decode(loom_store_query:encode(E)),
        ?assertEqual(loom_budget:projection(E),loom_budget:projection(Small)),
        ?assertEqual(loom_operation_capacity:projection(E),loom_operation_capacity:projection(Small)),
        ?assertEqual(loom_store_accounting:charge(E),loom_store_accounting:charge(Small)),
        ?assertEqual(loom_store_accounting:held(E),loom_store_accounting:held(Small)),
        ?assertEqual(<<>>,Small#execution.output)
    end,loom_store_accounting_tests:cases()).

malformed_projection_test()->
    [?assertError({postgres,invalid_store_encoding},loom_store_query:decode(B)) || B <-
        [<<"[\"loom-query-unknown\"]">>,<<"[\"loom-query-e1\",0]">>,
         <<"[\"loom-query-p1\",",(binary:copy(<<"[">>,100))/binary>>]].

worker_caller_death_test() ->
    Parent=self(),
    {Caller,C}=spawn_monitor(fun()->loom_query_worker:call(fun()->
        Parent!{query_worker,self()},receive never->ok end
    end) end),
    Worker=receive {query_worker,W}->W after 1000->error(start_timeout) end,
    M=monitor(process,Worker),exit(Caller,kill),
    receive {'DOWN',C,process,Caller,killed}->ok after 1000->error(caller_leak) end,
    receive {'DOWN',M,process,Worker,killed}->ok after 1000->error(worker_leak) end.

worker_result_test() ->
    ?assertEqual({ok,42},loom_query_worker:call(fun()->{ok,42} end)),
    ?assertError(fixture,loom_query_worker:call(fun()->error(fixture) end)).

native_project_fallback_test() ->
    P=#project{id= <<0>>,status=active},
    ?assertEqual(P,loom_store_query:decode(loom_store_query:encode(P))).

worker_heap_bound_test() ->
    ?assertMatch({error,#{code:=unavailable}},
        loom_query_worker:call(fun()->lists:seq(1,40000000) end)).

compact_identifier_test() ->
    Ids=[<<"wf-",(binary:copy(<<"a">>,64))/binary>>,
         <<"task-",(binary:copy(<<"b">>,64))/binary>>,
         <<"wf-",(binary:copy(<<"A">>,64))/binary>>,
         <<"wf-",(binary:copy(<<"x">>,64))/binary>>,
         <<"w:not-a-hash">>,<<0,255>>],
    lists:foreach(fun(Id)->
        E=#execution{id=Id,project_id=Id,task_id=Id},
        ?assertEqual(E,loom_store_query:decode(loom_store_query:encode(E)))
    end,Ids).

legacy_projection_decode_test() ->
    Id= <<"wf-",(binary:copy(<<"a">>,64))/binary>>,
    Task= <<"task-",(binary:copy(<<"b">>,64))/binary>>,
    %% The original positional format encoded the complete identifier as base64.
    B=iolist_to_binary(json:encode([<<"loom-query-e1">>,base64:encode(<<"e">>),
        base64:encode(Id),base64:encode(Task),1,<<"running">>,[],[],false,[],[]])),
    ?assertEqual(#execution{id= <<"e">>,project_id=Id,task_id=Task},loom_store_query:decode(B)).
