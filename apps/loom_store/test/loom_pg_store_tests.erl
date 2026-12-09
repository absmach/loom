%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

-module(loom_pg_store_tests).
-include_lib("eunit/include/eunit.hrl").
-include("loom_store.hrl").

shared_memory_test() -> {ok,H}=loom_store:open(<<"shared">>,ets),shared(H).
postgres_test_()->case os:getenv("LOOM_PG_TEST_PORT") of false->[];_-> {timeout,180,fun postgres/0} end.

postgres()->
    {ok,_}=application:ensure_all_started(loom_store),
    Admin=config("LOOM_PG_TEST_MIGRATOR_PASSWORD",<<"loom_migrator">>),
    C=config("LOOM_PG_TEST_RUNTIME_PASSWORD",<<"loom_runtime">>),
    {ok,#{schema_version:=1}}=loom_pg_migrations:migrate(Admin,1),
    ?assertEqual({error,incompatible_schema},loom_pg_migrations:check(Admin)),
    {ok,Upgrade}=loom_pg_connection:open(Admin),{ok,Payload}=loom_pg_codec:encode(#{retained=>true}),
    {ok,1}=q(Upgrade,"INSERT INTO loom.instances(instance_id,activation,payload) VALUES ($1,'importing',$2)",[<<"upgrade-sentinel">>,Payload]),
    {ok,#{schema_version:=2}}=loom_pg_migrations:migrate(Admin,2),
    {ok,#{schema_version:=3}}=loom_pg_migrations:migrate(Admin,3),
    {ok,#{schema_version:=4}}=loom_pg_migrations:migrate(Admin,4),
    upgrade_accounting(Upgrade),
    upgrade_accounting_rollback(Admin,Upgrade),
    {ok,#{schema_version:=5}}=loom_pg_migrations:migrate(Admin,5),
    check_upgrade_accounting(Upgrade),
    loom_pg_pending_tests:upgrade(Admin,Upgrade),
    {ok,_,[{Payload}]}=q(Upgrade,"SELECT payload FROM loom.instances WHERE instance_id=$1",[<<"upgrade-sentinel">>]),
    ?assertEqual({error,migration_failed},loom_pg_migrations:migrate(Admin,1)),
    epgsql:close(Upgrade),
    ok=loom_pg_migrations:grant_runtime(Admin,<<"loom_runtime">>),
    {ok,Pool}=loom_pg_pool:start(loom_pg2_test_pool,C),
    {ok,H}=loom_store_pg:open(<<"shared">>,Pool),
    try
        shared(H),
        query_projections(H), query_transfer_guard(H), record_families(H), scoped_reads(Pool), accounting_sql(Pool), loom_pg_pending_tests:postgres(Pool), loom_store_discovery_tests:postgres(Pool), loom_store_builds_tests:postgres(Pool),
        {ok,Other}=loom_store_pg:open(<<"isolated">>,Pool),
        ?assertEqual([],loom_store:list(Other,projects)),
        ?assertError({postgres,incompatible_transaction},loom_store:transaction(H,fun()->loom_store:get(Other,projects,<<"a">>) end)),
        loom_store_pg:close(Other),
        races(H), writer_admission(H), readers_beside_writers(H), snapshots(H), counter_order(H), killed_transaction(H), acknowledged_cleanup(Pool), index_plans(H), receipt_index(Admin,<<"shared">>), serialization(H,Admin), authorized_commands(H), deadlock(H,Admin),
        owner_checks(H,Pool,Admin), frozen_owner(Pool,Admin), inflight_fence(Pool,Admin), importing(Pool,Admin), cross_vm(Pool,C,Admin),
        lost_commit(C),
        ?assertError({postgres,explicit_instance_required},loom_store_pg:init())
    after loom_store_pg:close(H),loom_pg_pool:stop(Pool) end.

query_projections(H={loom_store_pg,#{instance:=I}})->
    Scope=#{tenant=><<0,255>>,application=><<"app">>,resource=><<"runs">>},
    {ok,Full}=loom_store:workflow_range(H,Scope,10,12,3),
    Expected={ok,[loom_store_query:compact(P)||P<-Full]},
    ?assertEqual(Expected,loom_store:workflow_query_range(H,Scope,10,12,3)),
    ?assertEqual(Expected,loom_store:workflow_query_range(H,Scope,10,12,2)),
    ?assertEqual({error,query_limit_exceeded},loom_store:workflow_query_range(H,Scope,10,12,1)),
    ?assertEqual({ok,[]},loom_store:workflow_query_range(H,#{},0,100,5)),
    {ok,Attempts}=loom_store:workflow_executions(H,[<<"a">>],1),
    ?assertEqual({ok,[loom_store_query:compact(E)||E<-Attempts]},loom_store:workflow_query_executions(H,[<<"a">>],1)),
    %% Upgraded rows remain readable without rewriting private evidence.
    ok=loom_store:transaction(H,fun()->
        {ok,2}=loom_pg_tx:query(H,"UPDATE loom.workflows SET query_payload=NULL WHERE instance_id=$1",[I]),
        {ok,1}=loom_pg_tx:query(H,"UPDATE loom.attempts SET query_payload=NULL WHERE instance_id=$1",[I]),ok
    end),
    ?assertEqual({ok,Full},loom_store:workflow_query_range(H,Scope,10,12,3)),
    ?assertEqual({ok,Attempts},loom_store:workflow_query_executions(H,[<<"a">>],1)),
    [ok=loom_store:put(H,projects,P)||P<-Full],
    [ok=loom_store:put(H,executions,E)||E<-Attempts],
    %% Collection reads must not deserialize full payloads or hydrate commands.
    ?assertError(projection_rollback,loom_store:transaction(H,fun()->
        {ok,2}=loom_pg_tx:query(H,"UPDATE loom.workflows SET payload=$2 WHERE instance_id=$1",[I,<<"poison">>]),
        ?assertEqual(Expected,loom_store:workflow_query_range(H,Scope,10,12,3)),
        error(projection_rollback)
    end)),
    ?assertEqual({ok,Full},loom_store:workflow_range(H,Scope,10,12,3)),
    ?assertEqual(Expected,loom_store:workflow_query_range(H,Scope,10,12,3)).

query_transfer_guard(H={loom_store_pg,#{instance:=I}})->
    Scope=#{tenant=><<"large-query-fixture">>},
    ?assertError(resource_rollback,loom_store:transaction(H,fun()->
        %% Invalid bytes deliberately prove the byte guard runs before decoding.
        {ok,17}=loom_pg_tx:query(H,
            "INSERT INTO loom.workflows(instance_id,workflow_id,status,revision,payload,scope,created_at_ms,query_payload) "
            "SELECT $1,convert_to('large-query-'||n,'UTF8'),'completed',0,$2,$3,10,convert_to(repeat('x',4194304),'UTF8') "
            "FROM generate_series(1,17) n",
            [I,loom_pg_records:encode(#project{id= <<"large">>}),loom_pg_records:encode(Scope)]),
        ?assertEqual({error,query_limit_exceeded},loom_store:workflow_query_range(H,Scope,0,100,200000)),
        error(resource_rollback)
    end)),
    ?assertEqual({ok,[]},loom_store:workflow_query_range(H,Scope,0,100,200000)).

memory_accounting_test()->
    {ok,H}=loom_store:open(<<"memory-accounting">>,ets),
    accounting(H).

upgrade_accounting(P)->
    I= <<"upgrade-sentinel">>,
    {ok,1}=q(P,"INSERT INTO loom.workflows(instance_id,workflow_id,status,revision,payload) VALUES ($1,$2,'completed',0,$3)",
        [I,<<"w">>,loom_pg_records:encode(#project{id= <<"w">>})]),
    %% More than one backfill page, including opaque host atoms absent in the VM.
    [{Base,_,_}|_]=loom_store_accounting_tests:cases(),
    Entries=[Base#execution{id=integer_to_binary(N),result=#{budget_usage=>N,
        budget_corrections=>[#{usage_microunits=>N+1,receipt_ref=>integer_to_binary(N)}],host_extension=>fixture_atom}}
        ||N<-lists:seq(1,130)],
    lists:foreach(fun(E)->
        B=binary:replace(loom_pg_records:encode(E),<<"fixture_atom">>,<<"unloaded_host_atom_loom_accounting_upgrade_1849">>),
        {ok,1}=q(P,"INSERT INTO loom.attempts(instance_id,workflow_id,attempt_id,attempt_number,status,payload) "
            "VALUES ($1,$2,$3,1,'running',$4)",[I,<<"w">>,E#execution.id,B])
    end,Entries),ok.
upgrade_accounting_rollback(Admin,P)->
    {ok,1}=q(P,"INSERT INTO loom.attempts(instance_id,workflow_id,attempt_id,attempt_number,status,payload) "
        "VALUES ($1,$2,$3,1,'running',$4)",[<<"upgrade-sentinel">>,<<"w">>,<<"zz-broken">>,<<"malformed">>]),
    ?assertEqual({error,migration_failed},loom_pg_migrations:migrate(Admin)),
    ?assertEqual({ok,#{schema_version=>4}},loom_pg_migrations:migrate(Admin,4)),
    {ok,_,[{null}]}=q(P,"SELECT to_regclass('loom.usage_correction_refs')",[]),
    {ok,1}=q(P,"DELETE FROM loom.attempts WHERE instance_id=$1 AND attempt_id=$2",[<<"upgrade-sentinel">>,<<"zz-broken">>]),ok.

check_upgrade_accounting(P)->
    {ok,_,[{130,<<"8645">>,130}]}=q(P,"SELECT count(*),sum(charge_microunits)::text,count(*) FILTER (WHERE capacity_held) "
        "FROM loom.attempts WHERE instance_id=$1",[<<"upgrade-sentinel">>]),
    {ok,_,[{130}]}=q(P,"SELECT count(*) FROM loom.usage_correction_refs WHERE instance_id=$1",[<<"upgrade-sentinel">>]),
    {ok,_,[{B}]}=q(P,"SELECT payload FROM loom.attempts WHERE instance_id=$1 AND attempt_id=$2",[<<"upgrade-sentinel">>,<<"1">>]),
    ?assertNotEqual(nomatch,binary:match(B,<<"unloaded_host_atom_loom_accounting_upgrade_1849">>)),
    ?assertError(badarg,binary_to_existing_atom(<<"unloaded_host_atom_loom_accounting_upgrade_1849">>,utf8)).

accounting(H)->
    ok=loom_store:put(H,projects,#project{id= <<"w">>}),
    Cases=loom_store_accounting_tests:cases(),
    [ok=loom_store:put(H,executions,E)||{E,_,_}<-Cases],
    Expected=lists:sum([N||{_,N,_}<-Cases,is_integer(N)]),
    ?assertEqual(#{unknown=>true,global=>Expected,workflow=>Expected},loom_store:budget_totals(H,<<"w">>)),
    ?assertEqual(#{unknown=>true,global=>Expected,workflow=>0},loom_store:budget_totals(H,<<"other">>)),
    ?assertEqual(length([Hld||{_,_,Hld}<-Cases,Hld]),loom_store:held_count(H)),
    ?assert(loom_store:correction_receipt_used(H,<<0,255>>)),
    ?assertNot(loom_store:correction_receipt_used(H,<<"absent">>)),
    [ok=loom_store:delete(H,executions,E#execution.id)||{E,unknown,_}<-Cases],
    ?assertEqual(false,maps:get(unknown,loom_store:budget_totals(H,<<"w">>))),
    {Corrected,_,_}=lists:nth(15,Cases),
    ?assertError(accounting_rollback,loom_store:transaction(H,fun()->
        ok=loom_store:put(H,executions,Corrected#execution{result=#{budget_usage=>900,
            budget_corrections=>[#{usage_microunits=>999,receipt_ref=><<"rolled-back">>}]}}),
        error(accounting_rollback)
    end)),
    %% ETS has no rollback contract; SQL assertion lives in accounting_sql/1.
    case H of {loom_store_pg,_}->
        ?assertNot(loom_store:correction_receipt_used(H,<<"rolled-back">>)),
        ?assertEqual(Expected,maps:get(global,loom_store:budget_totals(H,<<"w">>)));
        _->ok
    end,
    ok=loom_store:put(H,executions,Corrected#execution{result=#{budget_usage=>1}}),
    ?assertNot(loom_store:correction_receipt_used(H,<<0,255>>)),
    ok=loom_store:put(H,executions,Corrected),
    ok=loom_store:delete(H,executions,Corrected#execution.id),
    ?assertNot(loom_store:correction_receipt_used(H,<<0,255>>)),
    Costs=[#cost_ledger_entry{id=integer_to_binary(N),data=#{project_id=><<"w">>,amount=>N}}||N<-lists:seq(1,257)],
    [ok=loom_store:put(H,cost_ledger,C)||C<-Costs],
    ?assertEqual(33153,loom_store:fold_costs(H,fun(#cost_ledger_entry{data=#{amount:=N}},A)->N+A end,0)).

accounting_sql(Pool)->
    {ok,H={loom_store_pg,#{instance:=I}}}=loom_store_pg:open(<<"accounting">>,Pool),
    try
        accounting(H),
        {ok,Other}=loom_store_pg:open(<<"accounting-isolated">>,Pool),
        try
            ?assertEqual(#{unknown=>false,global=>0,workflow=>0},loom_store:budget_totals(Other,<<"w">>)),
            ?assertEqual(0,loom_store:held_count(Other)),
            ?assertNot(loom_store:correction_receipt_used(Other,<<"earlier">>))
        after loom_store_pg:close(Other) end,
        Before=loom_store:budget_totals(H,<<"w">>),
        ok=loom_store:transaction(H,fun()->
            {ok,_}=loom_pg_tx:query(H,"UPDATE loom.attempts SET payload=$2 WHERE instance_id=$1",[I,<<"poison">>]),ok
        end),
        %% Aggregation uses typed projections; no unrelated payload decoding.
        ?assertEqual(Before,loom_store:budget_totals(H,<<"w">>)),
        ?assertNot(loom_store:correction_receipt_used(H,<<"absent">>)),
        Max=9007199254740991,
        ok=loom_store:transaction(H,fun()->
            {ok,1025}=loom_pg_tx:query(H,"INSERT INTO loom.attempts(instance_id,workflow_id,attempt_id,attempt_number,status,charge_microunits,capacity_held,reconciliation_pending,payload) "
                "SELECT $1,$2,id,1,'completed',$3,false,false,$4 FROM unnest($5::bytea[]) AS r(id)",
                [I,<<"w">>,Max,<<"fixture projection">>,[<<"max-",(integer_to_binary(N))/binary>>||N<-lists:seq(1,1025)]]),ok
        end),
        ?assertEqual(maps:get(global,Before)+1025*Max,maps:get(global,loom_store:budget_totals(H,<<"w">>)))
    after loom_store_pg:close(H) end.

scoped_reads(Pool)->
    {ok,H}=loom_store_pg:open(<<"scoped-reads">>,Pool),
    {loom_store_pg,#{instance:=I}}=H,
    Ps=[#project{id=Id,status=Status} || {Id,Status}<-[{<<0>>,active},{<<1>>,completed},
        {<<2>>,cancelling},{<<3>>,suspended},{<<4>>,active},{<<5>>,failed},{<<6>>,rejected},{<<7>>,cancelled}]],
    [ok=loom_store:put(H,projects,P)||P<-Ps],
    T=#task{id= <<"task">>,project_id= <<0>>},U=T#task{id= <<"other">>,project_id= <<1>>},
    ok=loom_store:put(H,tasks,T),ok=loom_store:put(H,tasks,U),
    E=#execution{id= <<"attempt">>,task_id=T#task.id,project_id= <<0>>,status=completed},
    Other=E#execution{id= <<"foreign">>,task_id=U#task.id,project_id= <<1>>},
    ok=loom_store:put(H,executions,E),ok=loom_store:put(H,executions,Other),
    try
        %% An unrelated poisoned payload proves scoped reads do not deserialize
        %% all instance records before filtering in the engine.
        ok=loom_store:transaction(H,fun()->
            {ok,1}=loom_pg_tx:query(H,"UPDATE loom.attempts SET payload=$2 WHERE instance_id=$1 AND workflow_id=$3",[I,<<"invalid">>,<<1>>]),
            {ok,1}=loom_pg_tx:query(H,"UPDATE loom.tasks SET payload=$2 WHERE instance_id=$1 AND workflow_id=$3",[I,<<"invalid">>,<<1>>]),ok
        end),
        ?assertEqual({error,query_limit_exceeded},loom_store:bounded_list(H,projects,7)),
        ?assertMatch({ok,[_,_,_,_,_,_,_,_]},loom_store:bounded_list(H,projects,8)),
        ?assertEqual([T],loom_store:workflow_records(H,tasks,<<0>>)),
        ?assertEqual([E],loom_store:workflow_records(H,executions,<<0>>)),
        ?assertEqual({error,query_limit_exceeded},loom_store_pg:workflow_records(H,executions,<<0>>,0)),
        ?assertEqual({ok,[]},loom_store_pg:workflow_records(H,tasks,<<"absent">>,1)),
        {[First,Second],Cursor}=loom_store:recovery_page(H,first,2),
        ?assertEqual([<<0>>,<<2>>],[First#project.id,Second#project.id]),
        ok=loom_store:put(H,projects,First#project{status=suspended}),
        ok=loom_store:put(H,projects,Second#project{status=suspended}),
        {[Last],done}=loom_store:recovery_page(H,Cursor,2),?assertEqual(<<4>>,Last#project.id),
        ?assertEqual({[],done},loom_store:recovery_page(H,<<4>>,2)),
        %% Native workflows are smaller, but an oversized legacy cohort must
        %% explicitly fail instead of invoking the old instance-wide fallback.
        Extra=[E#execution{id= <<"extra-",(integer_to_binary(N))/binary>>}||N<-lists:seq(1,10000)],
        ok=loom_store:transaction(H,fun()->
            {ok,10000}=loom_pg_tx:query(H,"INSERT INTO loom.attempts(instance_id,workflow_id,task_id,attempt_id,attempt_number,status,capacity_held,reconciliation_pending,payload) "
                "SELECT $1,$2,$3,id,1,'completed',false,false,data FROM unnest($4::bytea[],$5::bytea[]) AS r(id,data)",
                [I,<<0>>,T#task.id,[X#execution.id||X<-Extra],[loom_pg_records:encode(X)||X<-Extra]]),ok
        end),
        ?assertError({loom_store,query_limit_exceeded},loom_store:workflow_records(H,executions,<<0>>))
    after loom_store_pg:close(H) end.

writer_admission(H)->
    Parent=self(),
    Workers=[spawn_monitor(fun()->
        put(calls,0),
        ok=loom_store:transaction(H,fun()->
            put(calls,get(calls)+1),timer:sleep(10),loom_store:next_event_id(H),ok
        end),Parent!{writer_calls,get(calls)}
    end)||_<-lists:seq(1,12)],
    [receive {writer_calls,N}->?assertEqual(1,N) after 10000->error(writer_admission_timeout) end||_<-Workers],
    downs(Workers).

%% Writers queue for the instance writer lock without holding pooled
%% connections: a public read is answered at once while six slow writers wait,
%% though the pool has only four connections.
readers_beside_writers(H)->
    Parent=self(),
    Workers=[spawn_monitor(fun()->
        ok=loom_store:transaction(H,fun()->timer:sleep(300),loom_store:next_event_id(H),ok end),
        Parent!writer_done
    end)||_<-lists:seq(1,6)],
    timer:sleep(100),
    Started=erlang:monotonic_time(millisecond),
    ?assertMatch({ok,_},loom_pg_tx:fail_fast(fun()->loom_store:get(H,projects,<<"a">>) end)),
    ?assert(erlang:monotonic_time(millisecond)-Started<250),
    [receive writer_done->ok after 10000->error(writer_timeout) end||_<-Workers],
    downs(Workers).

shared(H)->
    Scope=#{tenant=><<0,255>>,application=><<"app">>,resource=><<"runs">>},
    A=project(<<"a">>,Scope,10,completed,20), B=project(<<"b">>,Scope,11,failed,null),
    C=project(<<"c">>,Scope,11,completed,21),
    lists:foreach(fun(P)->ok=loom_store:put(H,projects,P) end,[A,B,C]),
    ?assertEqual({ok,A},loom_store:get(H,projects,<<"a">>)),
    ?assert(loom_store:workflow_scope_matches(H,Scope,[])),
    ?assert(loom_store:workflow_scope_matches(H,Scope,[<<"a">>,<<"a">>,<<"b">>])),
    ?assertNot(loom_store:workflow_scope_matches(H,#{},[<<"a">>])),
    ?assertNot(loom_store:workflow_scope_matches(H,Scope,[<<"a">>,<<"missing">>])),
    ?assertEqual({ok,[C,B,A]},loom_store:workflow_range(H,Scope,10,12,3)),
    ?assertEqual({error,query_limit_exceeded},loom_store:workflow_range(H,Scope,10,12,2)),
    ?assertEqual({ok,[]},loom_store:workflow_range(H,#{},0,100,5)),
    ?assertEqual({ok,[A,C,B]},loom_store:workflow_finishes(H,Scope,[completed,failed],20,22,3)),
    ?assertEqual({ok,[B]},loom_store:workflow_finishes(H,Scope,[failed],90,100,3)),
    ?assertEqual({error,query_limit_exceeded},loom_store:workflow_finishes(H,Scope,[completed,failed],0,100,2)),
    T=#task{id= <<"task-a">>,project_id= <<"a">>},ok=loom_store:put(H,tasks,T),
    E=#execution{id= <<"execution-100">>,project_id= <<"a">>,task_id=T#task.id},ok=loom_store:put(H,executions,E),
    ?assertEqual({ok,[E]},loom_store:workflow_executions(H,[<<"a">>,<<"a">>],1)),
    ?assertEqual({error,query_limit_exceeded},loom_store:workflow_executions(H,[<<"a">>],0)),
    ok=loom_store:transaction(H,fun()->
        N=loom_store:next_event_id(H),
        ok=loom_store:append_event(H,#event{id=N,project_id= <<"a">>,type=created,payload=#{workflow_revision=>1}}),
        ?assertEqual(1,length(loom_store:list_events(H,<<"a">>)))
    end),
    ?assertException(error,_,loom_store:transaction(H,fun()->
        ok=loom_store:put(H,projects,A#project{status=cancelled}),
        _=loom_store:next_event_id(H),error(rollback_fixture)
    end)),
    ?assertEqual({ok,A},loom_store:get(H,projects,<<"a">>)),
    ?assert(loom_store:workflow_scope_matches(H,Scope,[])),
    ?assert(loom_store:workflow_scope_matches(H,Scope,[<<"a">>,<<"a">>,<<"b">>])),
    ?assertNot(loom_store:workflow_scope_matches(H,#{},[<<"a">>])),
    ?assertNot(loom_store:workflow_scope_matches(H,Scope,[<<"a">>,<<"missing">>])),
    ok=loom_store:transaction(H,fun()->
        ?assertEqual({ok,A},loom_store:read_transaction(H,fun()->loom_store:get(H,projects,<<"a">>) end)),ok
    end),
    ok=loom_store:delete(H,projects,<<"c">>),
    ?assertEqual({error,not_found},loom_store:get(H,projects,<<"c">>)),
    ?assertEqual({ok,[B,A]},loom_store:workflow_range(H,Scope,0,100,5)).

record_families(H)->
    Scope=#{tenant=><<"t">>},
    Rows=[{notifications,#notification{id= <<"note">>,project_id= <<"a">>}},
        {cost_ledger,#cost_ledger_entry{id= <<"cost">>,data=#{project_id=><<"a">>,amount=>7}}},
        {activity,#activity{id= <<"execution-100">>,data=#{next_sequence=>12,attempt_report=>#{revision=>2}}}},
        {bulk_commands,#bulk_command{id= <<"bulk">>,data=#{scope=>Scope,actor_id=><<"actor">>,digest=><<0,255>>}}},
        {capacity_controls,#capacity_control{id={command,Scope,<<"cmd">>},data=#{value=>null}}},
        {workflow_schedules,#workflow_schedule{id={Scope,<<"schedule">>},data=#{revision=>1,next_due=>null}}},
        {schedule_commands,#schedule_command{id={Scope,<<"cmd">>}}},
        {schedule_occurrences,#schedule_occurrence{id={{Scope,<<"schedule">>},1},data=#{workflow_id=>null}}}],
    lists:foreach(fun({Table,R})->ok=loom_store:put(H,Table,R),
        ?assertEqual({ok,R},loom_store:get(H,Table,element(2,R))),?assert(lists:member(R,loom_store:list(H,Table))) end,Rows),
    lists:foreach(fun({Table,R})->ok=loom_store:delete(H,Table,element(2,R)),
        ?assertEqual({error,not_found},loom_store:get(H,Table,element(2,R))) end,lists:reverse(Rows)),
    ?assertError({postgres,read_only_transaction},loom_store:read_transaction(H,fun()->loom_store:next_event_id(H) end)),
    ?assertError({postgres,sync_inside_transaction},loom_store:transaction(H,fun()->loom_store:sync(H) end)),
    N=loom_store:next_event_id(H),?assert(N>100),
    ?assertError(rollback_counter,loom_store:transaction(H,fun()->loom_store:next_event_id(H),error(rollback_counter) end)),
    ?assertEqual(N+1,loom_store:next_event_id(H)),
    Parent=self(),
    ok=loom_store:transaction(H,fun()->
        spawn(fun()->R=try loom_pg_tx:query(H,"SELECT 1",[]) catch error:{postgres,Why}->{error,Why} end,
            Parent!{escaped,R} end),
        receive {escaped,{error,transaction_required}}->ok after 2000->error(escaped_transaction) end
    end).

races(H)->
    P=#project{id= <<"race">>},
    Parent=self(),
    Workers=[spawn_monitor(fun()->receive go->ok end,
        R=loom_store:commit(H,[{projects,P#project.id,{error,not_found}}],
            [{projects,P#project{status=S}}],[]),Parent!{race,R}
    end)||S<-[completed,cancelled]],
    [Pid!go||{Pid,_}<-Workers],
    Results=[receive {race,R}->R after 10000->error(race_timeout) end||_<-Workers],
    ?assertEqual([ok,{error,conflict}],lists:sort(Results)),downs(Workers),
    {ok,Original}=loom_store:get(H,projects,P#project.id),
    ?assertEqual({error,conflict},loom_store:commit(H,[{projects,P#project.id,{ok,P}}],[{projects,P}],[])),
    ?assertEqual({ok,Original},loom_store:get(H,projects,P#project.id)).

snapshots(H)->
    P=#project{id= <<"snapshot">>},ok=loom_store:put(H,projects,P),Parent=self(),
    {Reader,M}=spawn_monitor(fun()->loom_store:read_transaction(H,fun()->
        {ok,P}=loom_store:get(H,projects,P#project.id),Parent!reading,
        receive continue->ok end,
        ?assertEqual({ok,P},loom_store:get(H,projects,P#project.id))
    end) end),
    receive reading->ok after 2000->error(reader_timeout) end,
    ok=loom_store:put(H,projects,P#project{status=completed}),Reader!continue,downs([{Reader,M}]),
    ?assertEqual({ok,P#project{status=completed}},loom_store:get(H,projects,P#project.id)).

counter_order(H)->
    Parent=self(),
    {First,M1}=spawn_monitor(fun()->
        ok=loom_store:transaction(H,fun()->
            N=loom_store:next_event_id(H),
            loom_store:append_event(H,#event{id=N,project_id= <<"a">>,type=ordered,payload=#{workflow_revision=>2}}),
            Parent!{allocated,self(),N},receive release->ok end
        end),Parent!first_committed
    end),
    N1=receive {allocated,First,Allocated}->Allocated after 3000->error(allocation_timeout) end,
    {Second,M2}=spawn_monitor(fun()->
        ok=loom_store:transaction(H,fun()->
            N=loom_store:next_event_id(H),
            loom_store:append_event(H,#event{id=N,project_id= <<"a">>,type=ordered,payload=#{workflow_revision=>3}}),
            Parent!{later,N},ok
        end)
    end),
    receive {later,_}->error(counter_passed_uncommitted_cursor) after 100->ok end,
    ?assert(lists:all(fun(E)->E#event.id<N1 end,loom_store:list_events(H,<<"a">>))),
    First!release,
    receive first_committed->ok after 5000->error(commit_timeout) end,
    receive {later,N2}->?assert(N2>N1) after 5000->error(counter_timeout) end,
    downs([{First,M1},{Second,M2}]).

killed_transaction(H)->
    Parent=self(),
    {P,M}=spawn_monitor(fun()->loom_store:transaction(H,fun()->
        loom_store:put(H,projects,#project{id= <<"killed-write">>}),Parent!staged,
        receive never->ok end
    end) end),
    receive staged->ok after 3000->error(staged_timeout) end,
    exit(P,kill),receive {'DOWN',M,process,P,killed}->ok after 3000->error(kill_timeout) end,
    ?assertEqual({error,not_found},loom_store:get(H,projects,<<"killed-write">>)),
    ok=loom_store:put(H,projects,#project{id= <<"after-kill">>}).

acknowledged_cleanup(Pool)->
    ?assertEqual(committed,loom_pg_pool:with_connection(Pool,fun(P)->
        {ok,[],[]}=q(P,"BEGIN",[]),
        {ok,[],[]}=q(P,"COMMIT",[]),
        %% Simulate connection loss strictly after the server acknowledgement.
        M=monitor(process,P),exit(P,kill),receive {'DOWN',M,process,P,_}->ok end,
        committed
    end)).

index_plans(H)->
    Scope=loom_pg_records:encode(#{tenant=><<0,255>>,application=><<"app">>,resource=><<"runs">>}),
    {loom_store_pg,#{instance:=I}}=H,
    loom_store:read_transaction(H,fun()->
        loom_pg_tx:query(H,"SET LOCAL enable_seqscan=off",[]),
        Checks=[{"EXPLAIN (ANALYZE,BUFFERS) SELECT payload FROM loom.workflows WHERE instance_id=$1 AND scope=$2 "
            "AND created_at_ms>=0 AND created_at_ms<100 ORDER BY created_at_ms DESC,workflow_id DESC LIMIT 5",[I,Scope],<<"workflows_created">>},
            {"EXPLAIN (ANALYZE,BUFFERS) SELECT payload FROM loom.attempts WHERE instance_id=$1 AND workflow_id=$2 ORDER BY attempt_id LIMIT 5",[I,<<"a">>],[<<"attempts_workflow">>,<<"attempts_instance_id_workflow_id_attempt_id_key">>]},
            {"EXPLAIN (ANALYZE,BUFFERS) SELECT payload FROM loom.tasks WHERE instance_id=$1 AND workflow_id=$2 ORDER BY task_id LIMIT 5",[I,<<"a">>],<<"tasks_instance_id_workflow_id_task_id_key">>},
            {"EXPLAIN (ANALYZE,BUFFERS) SELECT payload FROM loom.workflows WHERE instance_id=$1 AND status IN ('active','cancelling') AND workflow_id>$2 ORDER BY workflow_id LIMIT 5",[I,<<>>],<<"workflows_recovery">>},
            {"EXPLAIN (ANALYZE,BUFFERS) SELECT count(*) FROM loom.attempts WHERE instance_id=$1 AND capacity_held",[I],<<"attempts_held">>},
            {"EXPLAIN (ANALYZE,BUFFERS) SELECT sum(charge_microunits) FROM loom.attempts WHERE instance_id=$1",[I],<<"attempts_accounting">>},
            %% On an empty table the planner ties this index with correction_refs_attempt;
            %% receipt_index/2 checks the primary key alone serves the lookup.
            {"EXPLAIN (ANALYZE,BUFFERS) SELECT EXISTS(SELECT 1 FROM loom.usage_correction_refs WHERE instance_id=$1 AND receipt_ref=$2)",[I,<<"ref">>],[<<"usage_correction_refs_pkey">>,<<"correction_refs_attempt">>]}],
        lists:foreach(fun({SQL,Args,Index})->
            {ok,_,Rows}=loom_pg_tx:query(H,SQL,Args),
            Plan=iolist_to_binary([B||{B}<-Rows]),
            Choices=case is_list(Index) of true->Index;false->[Index] end,
            ?assert(lists:any(fun(Name)->binary:match(Plan,Name)=/=nomatch end,Choices))
        end,Checks)
    end).

%% A receipt lookup is served by the primary key: with the attempt index out of
%% the way (in a rolled-back admin transaction), the plan still scans no table.
receipt_index(Admin,I)->
    {ok,A}=loom_pg_connection:open(Admin),
    try
        {ok,_,_}=q(A,"BEGIN",[]),
        {ok,_,_}=q(A,"SET LOCAL enable_seqscan=off",[]),
        {ok,_,_}=q(A,"DROP INDEX loom.correction_refs_attempt",[]),
        {ok,_,Rows}=q(A,"EXPLAIN SELECT EXISTS(SELECT 1 FROM loom.usage_correction_refs WHERE instance_id=$1 AND receipt_ref=$2)",
            [I,<<"ref">>]),
        Plan=iolist_to_binary([B||{B}<-Rows]),
        ?assertNotEqual(nomatch,binary:match(Plan,<<"usage_correction_refs_pkey">>))
    after
        _=q(A,"ROLLBACK",[]),epgsql:close(A)
    end.

serialization(H,Admin)->
    {ok,A}=loom_pg_connection:open(Admin),
    {loom_store_pg,#{instance:=I}}=H,Parent=self(),
    {W,M}=spawn_monitor(fun()->
        erlang:put(invocations,0),erlang:put(policy_calls,0),
        ok=loom_store:authorized_transaction(H,fun()->ready end,fun(ready)->
            ?assertNot(loom_pg_tx:active()),
            erlang:put(policy_calls,erlang:get(policy_calls)+1),ok
        end,fun(ready)->
            N=erlang:get(invocations)+1,erlang:put(invocations,N),
            _=loom_pg_tx:query(H,"SELECT value FROM loom.counters WHERE instance_id=$1",[I]),
            case N of 1->Parent!{snapshot,self()},receive continue->ok end;_->ok end,
            _=loom_store:next_event_id(H),ok
        end),?assertEqual(1,erlang:get(policy_calls)),Parent!{retried,erlang:get(invocations)}
    end),
    receive {snapshot,W}->ok after 2000->error(snapshot_timeout) end,
    {ok,1}=q(A,"UPDATE loom.counters SET value=value+1 WHERE instance_id=$1",[I]),
    W!continue,receive {retried,N}->?assertEqual(2,N) after 10000->error(retry_timeout) end,
    downs([{W,M}]),
    ?assertError({postgres,{retry_exhausted,serialization_failure}},loom_store:transaction(H,fun()->
        loom_pg_tx:query(H,"DO $$ BEGIN RAISE EXCEPTION 'fixture' USING ERRCODE='40001'; END $$",[])
    end)),
    epgsql:close(A).

authorized_commands(H)->
    Read=fun()->loom_store:get(H,capacity_controls,policy_fixture) end,
    Write=fun(_)->error(unauthorized_write) end,
    Deny=fun(_)->?assertNot(loom_pg_tx:active()),{error,forbidden} end,
    ?assertEqual({error,forbidden},loom_store:authorized_transaction(H,Read,Deny,Write)),
    ?assertError(policy_failure,loom_store:authorized_transaction(H,Read,fun(_)->error(policy_failure) end,Write)),
    ?assertError({postgres,incompatible_transaction},loom_store:transaction(H,fun()->
        loom_store:authorized_transaction(H,Read,Deny,Write)
    end)),
    erlang:put(snapshot_calls,0),erlang:put(write_calls,0),erlang:put(policy_calls,0),
    RetryRead=fun()->
        N=erlang:get(snapshot_calls)+1,erlang:put(snapshot_calls,N),
        case N of 1->loom_pg_tx:query(H,"DO $$ BEGIN RAISE EXCEPTION 'fixture' USING ERRCODE='40001'; END $$",[]);
            _->Read() end
    end,
    Policy=fun({error,not_found})->
        ?assertNot(loom_pg_tx:active()),erlang:put(policy_calls,erlang:get(policy_calls)+1),
        ?assertError({postgres,authorization_reentry},Read()),
        ?assertError({postgres,authorization_reentry},loom_store:authorized_transaction(H,Read,Deny,Write)),ok
    end,
    RetryWrite=fun({error,not_found})->
        N=erlang:get(write_calls)+1,erlang:put(write_calls,N),
        case N of 1->loom_pg_tx:query(H,"DO $$ BEGIN RAISE EXCEPTION 'fixture' USING ERRCODE='40P01'; END $$",[]);
            _->loom_store:put(H,capacity_controls,#capacity_control{id=policy_fixture,data=#{allowed=>true}}) end
    end,
    ?assertEqual(ok,loom_store:authorized_transaction(H,RetryRead,Policy,RetryWrite)),
    ?assertEqual({2,1,2},{erlang:get(snapshot_calls),erlang:get(policy_calls),erlang:get(write_calls)}),
    ?assertMatch({ok,#capacity_control{data=#{allowed:=true}}},Read()).

deadlock(H,Admin)->
    %% Force a real cycle. PostgreSQL may choose either participant as victim.
    {ok,A}=loom_pg_connection:open(Admin),
    {ok,[],[]}=q(A,"CREATE TABLE public.pg2_deadlock(id integer PRIMARY KEY,value integer)",[]),
    {ok,2}=q(A,"INSERT INTO public.pg2_deadlock VALUES (1,0),(2,0)",[]),
    {ok,[],[]}=q(A,"GRANT SELECT,UPDATE ON public.pg2_deadlock TO loom_runtime",[]),
    q(A,"BEGIN",[]),q(A,"UPDATE public.pg2_deadlock SET value=value+1 WHERE id=2",[]),
    Parent=self(),
    {Worker,Monitor}=spawn_monitor(fun()->
        erlang:put(calls,0),
        ok=loom_store:transaction(H,fun()->
            N=erlang:get(calls)+1,erlang:put(calls,N),
            loom_pg_tx:query(H,"UPDATE public.pg2_deadlock SET value=value+1 WHERE id=1",[]),
            case N of 1->Parent!locked;_->ok end,
            loom_pg_tx:query(H,"UPDATE public.pg2_deadlock SET value=value+1 WHERE id=2",[]),ok
        end),Parent!{deadlock_done,erlang:get(calls)}
    end),
    receive locked->ok after 3000->error(lock_timeout) end,
    AdminResult=q(A,"UPDATE public.pg2_deadlock SET value=value+1 WHERE id=1",[]),
    q(A,"COMMIT",[]),
    receive {deadlock_done,Calls}->?assert(AdminResult=:={error,deadlock} orelse Calls>1)
    after 10000->error(deadlock_timeout) end,
    downs([{Worker,Monitor}]),
    %% Also deterministically qualify the retry classification if admin was victim.
    erlang:put(deadlock_calls,0),
    ok=loom_store:transaction(H,fun()->
        N=erlang:get(deadlock_calls)+1,erlang:put(deadlock_calls,N),
        case N of 1->loom_pg_tx:query(H,"DO $$ BEGIN RAISE EXCEPTION 'fixture' USING ERRCODE='40P01'; END $$",[]);_->ok end
    end),?assertEqual(2,erlang:get(deadlock_calls)),
    epgsql:close(A).

owner_checks(H,Pool,Admin)->
    ?assertEqual({error,instance_owned},loom_store_pg:open(<<"shared">>,Pool)),
    {ok,A}=loom_pg_connection:open(Admin),
    {ok,Fresh}=loom_store_pg:open(<<"owner-loss">>,Pool),
    {loom_store_pg,#{session:=Session,epoch:=Epoch,owner:=Owner}}=Fresh,
    M=monitor(process,Owner),
    {ok,_,[{true}]}=q(A,"SELECT pg_terminate_backend($1)",[Session]),
    receive {'DOWN',M,process,Owner,_}->ok after 6000->error(owner_loss_timeout) end,
    {ok,Replacement}=loom_store_pg:open(<<"owner-loss">>,Pool),
    {loom_store_pg,#{epoch:=NewEpoch}}=Replacement,?assert(NewEpoch>Epoch),
    ?assertError({postgres,owner_lost},loom_store:put(Fresh,projects,#project{id= <<"stale">>})),
    ?assertEqual([],loom_store:list(Replacement,projects)),
    ?assertEqual(ok,loom_store:sync(H)),loom_store_pg:close(Replacement),epgsql:close(A).

frozen_owner(Pool,Admin)->
    {ok,H={loom_store_pg,#{owner:=Owner,session:=Session,epoch:=Epoch}}}=loom_store_pg:open(<<"frozen-owner">>,Pool),
    ok=sys:suspend(Owner),
    try
        {ok,A}=loom_pg_connection:open(Admin),
        {ok,_,[{true}]}=q(A,"SELECT pg_terminate_backend($1)",[Session]),epgsql:close(A),
        {ok,Next={loom_store_pg,#{epoch:=New}}}=loom_store_pg:open(<<"frozen-owner">>,Pool),
        ?assert(New>Epoch),
        %% Old local process still looks alive; PostgreSQL's epoch must fence it.
        ?assertError({postgres,stale_owner},loom_store:put(H,projects,#project{id= <<"stale">>})),
        ?assertEqual([],loom_store:list(Next,projects)),loom_store_pg:close(Next)
    after sys:resume(Owner) end.

inflight_fence(Pool,Admin)->
    {ok,H={loom_store_pg,#{session:=Session}}}=loom_store_pg:open(<<"inflight">>,Pool),Parent=self(),
    {W,M}=spawn_monitor(fun()->
        R=try loom_store:transaction(H,fun()->
            loom_store:put(H,projects,#project{id= <<"uncommitted">>}),Parent!{holding,self()},
            receive continue->ok end
        end) catch error:{postgres,Why}->{error,Why} end,Parent!{fenced,R}
    end),
    receive {holding,W}->ok after 3000->error(holding_timeout) end,
    {ok,A}=loom_pg_connection:open(Admin),
    {ok,_,[{true}]}=q(A,"SELECT pg_terminate_backend($1)",[Session]),epgsql:close(A),
    %% Advancing the epoch cannot jump ahead of an in-flight old transaction.
    ?assertEqual({error,lock_timeout},loom_store_pg:open(<<"inflight">>,Pool)),
    W!continue,receive {fenced,{error,_}}->ok after 5000->error(fencing_timeout) end,downs([{W,M}]),
    {ok,Next}=loom_store_pg:open(<<"inflight">>,Pool),
    ?assertEqual([],loom_store:list(Next,projects)),loom_store_pg:close(Next).

importing(Pool,Admin)->
    {ok,A}=loom_pg_connection:open(Admin),{ok,B}=loom_pg_codec:encode(#{}),
    {ok,1}=q(A,"INSERT INTO loom.instances(instance_id,activation,payload) VALUES ($1,'importing',$2)",[<<"staging">>,B]),
    ?assertEqual({error,instance_not_ready},loom_store_pg:open(<<"staging">>,Pool)),epgsql:close(A).

cross_vm(Pool,C,Admin)->
    %% Host vocabulary must be loaded before existing-atom decoding after restart.
    {module,loom_pg_owner_fixture}=code:ensure_loaded(loom_pg_owner_fixture),
    Paths=[filename:dirname(code:which(M))||M<-[loom_pg_owner_fixture,loom_store,epgsql,pooler]],
    {ok,Peer,_}=peer:start_link(#{connection=>standard_io,args=>["+S","2:2","-pa"|lists:usort(Paths)]}),unlink(Peer),
    try
        {ok,_}=peer:call(Peer,loom_pg_owner_fixture,start,[<<"cross-vm">>,C]),
        #{session:=Session,epoch:=Epoch}=peer:call(Peer,loom_pg_owner_fixture,info,[]),
        ?assertEqual({error,instance_owned},loom_store_pg:open(<<"cross-vm">>,Pool)),
        ok=peer:call(Peer,loom_pg_owner_fixture,write,[]),
        {ok,A}=loom_pg_connection:open(Admin),
        {ok,_,[{true}]}=q(A,"SELECT pg_terminate_backend($1)",[Session]),epgsql:close(A),
        {ok,Next}=loom_store_pg:open(<<"cross-vm">>,Pool),
        {loom_store_pg,#{epoch:=E2}}=Next,?assert(E2>Epoch),
        ?assertMatch({error,_},peer:call(Peer,loom_pg_owner_fixture,write,[])),
        ?assertMatch({ok,#capacity_control{}},loom_store:get(Next,capacity_controls,remote)),
        loom_store_pg:close(Next)
    after peer:stop(Peer) end,
    {ok,Peer2,_}=peer:start_link(#{connection=>standard_io,args=>["+S","2:2","-pa"|lists:usort(Paths)]}),unlink(Peer2),
    {ok,_}=peer:call(Peer2,loom_pg_owner_fixture,start,[<<"dead-vm">>,C]),
    #{epoch:=Old}=peer:call(Peer2,loom_pg_owner_fixture,info,[]),
    OsPid=peer:call(Peer2,os,getpid,[]),
    _=os:cmd("kill -KILL "++integer_to_list(list_to_integer(OsPid))),
    {ok,Recovered}=wait_owner(<<"dead-vm">>,Pool,100),
    {loom_store_pg,#{epoch:=New}}=Recovered,?assert(New>Old),loom_store_pg:close(Recovered),
    try peer:stop(Peer2) catch _:_ ->ok end.

lost_commit(C)->
    Proxy=C#{port=>list_to_integer(os:getenv("LOOM_PG_COMMIT_PROXY_PORT"))},
    {ok,Pool}=loom_pg_pool:start(loom_pg2_proxy_pool,Proxy),
    {ok,H}=loom_store_pg:open(<<"lost-commit">>,Pool),erlang:put(commit_calls,0),erlang:put(commit_policy_calls,0),
    Receipt=#capacity_control{id=receipt,data=#{outcome=>committed}},
    try
        ?assertError({postgres,commit_unknown},loom_store:authorized_transaction(H,fun()->ready end,
        fun(ready)->?assertNot(loom_pg_tx:active()),erlang:put(commit_policy_calls,erlang:get(commit_policy_calls)+1),ok end,
        fun(ready)->
            erlang:put(commit_calls,erlang:get(commit_calls)+1),
            loom_pg_tx:query(H,"SELECT 'loom_pg2_drop_commit_reply'",[]),
            loom_store:put(H,capacity_controls,Receipt)
        end)),
        ?assertEqual(1,erlang:get(commit_calls)),
        ?assertEqual(1,erlang:get(commit_policy_calls)),
        ?assertEqual({ok,Receipt},loom_store:get(H,capacity_controls,receipt))
    after loom_store_pg:close(H),loom_pg_pool:stop(Pool) end.

wait_owner(_,_,0)->error(owner_recovery_timeout);
wait_owner(Id,Pool,N)->case loom_store_pg:open(Id,Pool) of {ok,_}=R->R;_->timer:sleep(25),wait_owner(Id,Pool,N-1) end.
downs(Pairs)->[receive {'DOWN',M,process,P,normal}->ok after 10000->error(worker_failed) end||{P,M}<-Pairs],ok.
project(Id,Scope,At,S,Finish)->#project{id=Id,status=S,planning_context=#{workflow=>#{context=>#{scope=>Scope},created_at=>At,finished_at=>Finish}}}.
q(P,S,A)->loom_pg_connection:query(P,S,A).
config(Var,User)->#{host=><<"127.0.0.1">>,port=>list_to_integer(os:getenv("LOOM_PG_TEST_PORT")),database=><<"loom_pg2">>,
    username=>User,password=>list_to_binary(os:getenv(Var)),tls=>local,pool_size=>4,
    statement_timeout_ms=>3000,lock_timeout_ms=>2000,transaction_timeout_ms=>15000}.
