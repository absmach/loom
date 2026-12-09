%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

-module(loom_pg_pending_tests).
-include_lib("eunit/include/eunit.hrl").
-include("loom_store.hrl").
-export([upgrade/2,postgres/1]).

memory_test() -> {ok,H}=loom_store:open(<<"pending-memory">>,ets),queries(H).
projection_test() ->
    Ps=[project(<<0,255>>,scheduled,0),project(<<1>>,scheduled,9007199254740991),
        project(<<2>>,cancelled,10),project(<<3>>,started,10),project(<<4>>,blocked,10),
        project(<<5>>,interrupted,10),#project{id= <<6>>}],
    lists:foreach(fun(P)->
        ?assertEqual({P#project.id,loom_store_pending:retry_at(P)},loom_pg_pending_v6:project(loom_pg_records:encode(P)))
    end,Ps),
    lists:foreach(fun({S,Command}) ->
        E=attempt(<<"a">>,S,Command),
        ?assertEqual({E#execution.id,loom_store_pending:reconciliation(E)},loom_pg_pending_v6:attempt(loom_pg_records:encode(E)))
    end,[{checking,true},{checking,false},{checked,true},{interrupted,true},{failed,true}]).

project(Id,Status,At) -> #project{id=Id,status=suspended,planning_context=#{workflow=>#{
    retry_schedule=>#{status=>Status,not_before_unix_ms=>At},host_extension=>fixture_atom}}}.
attempt(Id,Status,Command) ->
    Check=case Command of true->#{status=>Status,command_id=><<"cmd">>};false->#{status=>Status} end,
    #execution{id=Id,project_id= <<"parent">>,status=uncertain,result=#{reconciliation=>Check,host_extension=>fixture_atom}}.
key(N) -> <<N:32/unsigned-big>>.

queries(H) ->
    %% 40 due candidates, tied due times, an inclusive boundary and opaque IDs.
    Ps=[project(key(N),scheduled,100+(N div 2))||N<-lists:seq(1,40)],
    Others=[project(<<"future">>,scheduled,121),project(<<"cancelled">>,cancelled,1),
        project(<<"started">>,started,1),project(<<"blocked">>,blocked,1),
        project(<<"interrupted">>,interrupted,1),#project{id= <<"parent">>,status=completed}],
    [ok=loom_store:put(H,projects,P)||P<-Ps++Others],
    ?assertEqual([],loom_store:due_retries(H,99,16)),
    ?assertEqual(lists:sublist(Ps,1),loom_store:due_retries(H,100,16)),
    ?assertEqual(lists:sublist(Ps,16),loom_store:due_retries(H,120,16)),
    ?assertEqual(Ps,loom_store:due_retries(H,120,1000)),
    [ok=loom_store:put(H,projects,project(P#project.id,cancelled,1))||P<-lists:sublist(Ps,16)],
    ?assertEqual(lists:sublist(Ps,17,16),loom_store:due_retries(H,120,16)),
    Es=[attempt(key(N),checking,true)||N<-lists:seq(1,260)],
    [ok=loom_store:put(H,executions,E)||E<-Es++[attempt(<<"done">>,checked,true),attempt(<<"no-command">>,checking,false)]],
    {Page,Cursor}=loom_store:reconciliation_page(H,first,128),
    ?assertEqual(lists:sublist(Es,128),Page),?assertEqual(key(128),Cursor),
    %% Recovery changes membership of the previous page. Keyset traversal must
    %% still visit every later attempt, unlike an OFFSET-based traversal.
    [ok=loom_store:put(H,executions,attempt(E#execution.id,interrupted,true))||E<-Page],
    {Second,Next}=loom_store:reconciliation_page(H,Cursor,128),
    ?assertEqual(lists:sublist(Es,129,128),Second),
    {Last,done}=loom_store:reconciliation_page(H,Next,128),
    ?assertEqual(lists:sublist(Es,257,4),Last),
    ?assertEqual({[],done},loom_store:reconciliation_page(H,key(260),128)),
    ?assertError(function_clause,loom_store:due_retries(H,120,0)).

postgres(Pool) ->
    {ok,H={loom_store_pg,#{instance:=I}}}=loom_store_pg:open(<<"pending-sql">>,Pool),
    try
        queries(H),
        Before=loom_store:due_retries(H,120,16), Pending=loom_store:reconciliation_page(H,first,128),
        ?assertError(pending_rollback,loom_store:transaction(H,fun()->
            loom_store:put(H,projects,project(key(17),started,1)),
            loom_store:put(H,executions,attempt(key(129),interrupted,true)),error(pending_rollback)
        end)),
        ?assertEqual(Before,loom_store:due_retries(H,120,16)),
        ?assertEqual(Pending,loom_store:reconciliation_page(H,first,128)),
        ok=loom_store:transaction(H,fun()->
            {ok,1}=loom_pg_tx:query(H,"UPDATE loom.workflows SET payload=$2 WHERE instance_id=$1 AND workflow_id=$3",[I,<<"poison">>,<<"cancelled">>]),
            {ok,1}=loom_pg_tx:query(H,"UPDATE loom.attempts SET payload=$2 WHERE instance_id=$1 AND attempt_id=$3",[I,<<"poison">>,<<"done">>]),ok
        end),
        %% Non-candidates are never decoded. The LIMIT is a work batch, not a
        %% truncation of accounting or authorization-visible query totals.
        ?assertEqual(Before,loom_store:due_retries(H,120,16)),
        ?assertEqual(Pending,loom_store:reconciliation_page(H,first,128)),
        {ok,Other}=loom_store_pg:open(<<"pending-isolated">>,Pool),
        try
            ?assertEqual([],loom_store:due_retries(Other,120,16)),
            ?assertEqual({[],done},loom_store:reconciliation_page(Other,first,128))
        after loom_store_pg:close(Other) end,
        plans(H,I)
    after loom_store_pg:close(H) end.
plans(H,I) -> loom_store:read_transaction(H,fun()->
    {ok,_,_}=loom_pg_tx:query(H,"SET LOCAL enable_seqscan=off",[]),
    lists:foreach(fun({S,Index})->
        {ok,_,Rows}=loom_pg_tx:query(H,["EXPLAIN (ANALYZE,BUFFERS) ",S],[I]),
        ?assertNotEqual(nomatch,binary:match(iolist_to_binary([B||{B}<-Rows]),Index))
    end,[{"SELECT payload FROM loom.workflows WHERE instance_id=$1 AND next_due_at_ms<=120 ORDER BY next_due_at_ms,workflow_id LIMIT 16",<<"workflows_due">>},
        {"SELECT payload FROM loom.attempts WHERE instance_id=$1 AND reconciliation_pending ORDER BY attempt_id LIMIT 129",<<"attempts_reconciliation">>}])
end).

upgrade(Admin,P) ->
    I= <<"upgrade-sentinel">>,
    Ps=[project(key(N),case N rem 2 of 0->scheduled;_->cancelled end,N)||N<-lists:seq(1,130)],
    Es=[(attempt(key(N),case N rem 2 of 0->checking;_->interrupted end,true))#execution{project_id= <<"w">>}
        ||N<-lists:seq(1,130)],
    PBs=[{X#project.id,host_bytes(X)}||X<-Ps],EBs=[{X#execution.id,host_bytes(X)}||X<-Es],
    [begin {ok,1}=q(P,"INSERT INTO loom.workflows(instance_id,workflow_id,status,revision,payload) VALUES ($1,$2,'suspended',0,$3)",[I,Id,B]) end||{Id,B}<-PBs],
    [begin {ok,1}=q(P,"INSERT INTO loom.attempts(instance_id,workflow_id,attempt_id,attempt_number,status,capacity_held,payload) VALUES ($1,$2,$3,1,'uncertain',true,$4)",[I,<<"w">>,Id,B]) end||{Id,B}<-EBs],
    %% Failure after preceding pages/updates must leave schema 5 and payloads intact.
    {ok,1}=q(P,"INSERT INTO loom.attempts(instance_id,workflow_id,attempt_id,attempt_number,status,capacity_held,payload) VALUES ($1,$2,$3,1,'uncertain',true,$4)",[I,<<"w">>,<<"zz-broken">>,<<"malformed">>]),
    ?assertEqual({error,migration_failed},loom_pg_migrations:migrate(Admin)),
    ?assertEqual({ok,#{schema_version=>5}},loom_pg_migrations:migrate(Admin,5)),
    {ok,_,[{0}]}=q(P,"SELECT count(*) FROM loom.workflows WHERE instance_id=$1 AND next_due_at_ms IS NOT NULL",[I]),
    {ok,_,[{null}]}=q(P,"SELECT to_regclass('loom.attempts_reconciliation')",[]),
    {ok,1}=q(P,"DELETE FROM loom.attempts WHERE instance_id=$1 AND attempt_id=$2",[I,<<"zz-broken">>]),
    ?assertEqual({ok,#{schema_version=>8}},loom_pg_migrations:migrate(Admin,8)),
    ?assertEqual({error,incompatible_schema},loom_pg_migrations:check(Admin)),
    Memory=memory_v17(P,I),
    ?assertEqual({ok,#{schema_version=>18}},loom_pg_migrations:migrate(Admin,18)),
    memory_v18(P,I,Memory),
    Discovery=discovery_v18(P,I),
    ?assertEqual({ok,#{schema_version=>19}},loom_pg_migrations:migrate(Admin,19)),
    discovery_v19(P,I,Discovery),
    Builds=builds_v19(P,I),
    ?assertEqual({ok,#{schema_version=>20}},loom_pg_migrations:migrate(Admin,20)),
    builds_v20(P,I,Builds),
    Notes=notifications_v20(P,I),
    ?assertEqual({ok,#{schema_version=>21}},loom_pg_migrations:migrate(Admin)),
    notifications_v21(P,I,Notes),
    {ok,_,[{0}]}=q(P,"SELECT count(*) FROM loom.workflows WHERE query_payload IS NOT NULL",[]),
    {ok,_,[{0}]}=q(P,"SELECT count(*) FROM loom.attempts WHERE query_payload IS NOT NULL",[]),
    {ok,_,[{65}]}=q(P,"SELECT count(*) FROM loom.workflows WHERE instance_id=$1 AND next_due_at_ms IS NOT NULL",[I]),
    {ok,_,[{65}]}=q(P,"SELECT count(*) FROM loom.attempts WHERE instance_id=$1 AND reconciliation_pending",[I]),
    lists:foreach(fun({Id,B})->
        ?assertEqual({ok,[{Id,B}]},read_bytes(P,"workflows","workflow_id",I,Id))
    end,PBs),
    lists:foreach(fun({Id,B})->
        ?assertEqual({ok,[{Id,B}]},read_bytes(P,"attempts","attempt_id",I,Id))
    end,EBs),
    ?assertError(badarg,binary_to_existing_atom(<<"unloaded_host_pending_v6_2985729">>,utf8)).
%% Durable memory written before schema 18 lived in capacity_controls; the
%% upgrade moves it into memory_entries (loom_pg_memory_v18) and leaves other
%% controls alone.
memory_v17(P,I)->
    Scope=#{application=><<"app">>,tenant=><<"t">>,resource=><<"r">>},
    Value=#{version=>1,value=>#{<<"visits">>=>3},revision=>7,updated_at_unix_ms=>5,
        updated_by=>#{actor_id=><<"user">>}},
    Seq=#{version=>1,next=>8,keys=>1},
    Other=#{version=>1,revision=>2,current=><<"v1">>},
    Rows=[{{memory,Scope,<<"profiles">>,<<"u/1">>},Value},{{memory_seq,Scope,<<"profiles">>},Seq},
        {{worker_build,Scope},Other}],
    [{ok,1}=q(P,"INSERT INTO loom.capacity_controls(instance_id,control_key,payload) VALUES ($1,$2,$3)",
        [I,loom_pg_records:encode(K),loom_pg_records:encode(#capacity_control{id=K,data=D})])||{K,D}<-Rows],
    {Scope,Value,Seq,Other}.
memory_v18(P,I,{Scope,Value,Seq,Other})->
    {ok,_,Moved}=q(P,"SELECT store,memory_key,expires_at_ms,payload FROM loom.memory_entries WHERE instance_id=$1 AND scope=$2 ORDER BY memory_key",
        [I,loom_pg_records:encode(Scope)]),
    ?assertEqual([{<<"profiles">>,<<>>,null,loom_pg_records:encode(#memory_entry{id={Scope,<<"profiles">>,<<>>},data=Seq})},
        {<<"profiles">>,<<"u/1">>,null,loom_pg_records:encode(#memory_entry{id={Scope,<<"profiles">>,<<"u/1">>},
            data=Value#{expires_at_unix_ms=>null}})}],Moved),
    {ok,_,Left}=q(P,"SELECT payload FROM loom.capacity_controls WHERE instance_id=$1",[I]),
    ?assertEqual([loom_pg_records:encode(#capacity_control{id={worker_build,Scope},data=Other})],[B||{B}<-Left]).
%% Runs written before schema 19 get their discovery flags from the upgrade
%% (loom_pg_discovery_v19), with their stored bytes and unknown atoms untouched.
discovery_v18(P,I)->
    Runs=[{<<"d-floor">>,#{event_history_floor=>3,event_history_limit=>2},{3,false,false}},
        {<<"d-archived">>,#{archive_digest=><<"h">>},{0,true,false}},
        {<<"d-scheduled">>,#{retry_schedule=>#{status=>scheduled,command=>#{step_id=><<"s">>}}},{0,false,true}},
        {<<"d-plain">>,#{revision=>2},{0,false,false}}],
    [begin
        B=host_bytes(#project{id=Id,status=completed,planning_context=#{workflow=>W#{host_extension=>fixture_atom}}}),
        {ok,1}=q(P,"INSERT INTO loom.workflows(instance_id,workflow_id,status,revision,payload) VALUES ($1,$2,'completed',0,$3)",[I,Id,B]),
        {Id,B,Flags}
    end||{Id,W,Flags}<-Runs].
discovery_v19(P,I,Runs)->
    lists:foreach(fun({Id,B,{Floor,Archived,Scheduled}})->
        ?assertEqual({ok,[{Id,B}]},read_bytes(P,"workflows","workflow_id",I,Id)),
        {ok,_,Row}=q(P,"SELECT history_floor,archived,retry_scheduled FROM loom.workflows WHERE instance_id=$1 AND workflow_id=$2",[I,Id]),
        ?assertEqual([{Floor,Archived,Scheduled}],Row)
    end,Runs).
%% Remote attempts written before schema 20 get their claiming build from the
%% upgrade (loom_pg_builds_v20), stored inline or field by field.
builds_v19(P,I)->
    Remote=fun(Build)->#{worker_build=><<"pin">>,remote_worker=>#{state=>completed,worker_build=>Build,host_extension=>fixture_atom}} end,
    Rows=[{<<"b-plain">>,#{},false,null},{<<"b-unclaimed">>,#{worker_build=><<"pin">>,remote_worker=>#{state=>queued}},true,null},
        {<<"b-null">>,Remote(null),true,null},{<<"b-v1">>,Remote(<<"v1">>),true,<<"v1">>}]
        ++[{<<"b-",(key(N))/binary>>,Remote(<<"v2">>),true,<<"v2">>}||N<-lists:seq(1,130)],
    Insert="INSERT INTO loom.attempts(instance_id,workflow_id,attempt_id,attempt_number,status,capacity_held,reconciliation_pending,remote_worker,payload) VALUES ($1,$2,$3,1,'completed',false,false,$4,$5)",
    Inline=[begin
        B=host_bytes(#execution{id=Id,project_id= <<"w">>,attempt=1,status=completed,result=R}),
        {ok,1}=q(P,Insert,[I,<<"w">>,Id,Flag,B]),{Id,B,Build}
    end||{Id,R,Flag,Build}<-Rows],
    Large=host_bytes(#execution{id= <<"b-large">>,project_id= <<"w">>,attempt=1,status=completed,
        result={<<"loom.pg.collection">>,<<"attempt-v1">>,1}}),
    {ok,1}=q(P,Insert,[I,<<"w">>,<<"b-large">>,true,Large]),
    {ok,1}=q(P,"INSERT INTO loom.attempt_fields(instance_id,attempt_id,field_key,payload) VALUES ($1,$2,$3,$4)",
        [I,<<"b-large">>,loom_pg_records:encode(remote_worker),host_bytes(maps:get(remote_worker,Remote(<<"v3">>)))]),
    [{<<"b-large">>,Large,<<"v3">>}|Inline].
builds_v20(P,I,Rows)->
    lists:foreach(fun({Id,B,Build})->
        ?assertEqual({ok,[{Id,B}]},read_bytes(P,"attempts","attempt_id",I,Id)),
        ?assertMatch({ok,_,[{Build}]},q(P,"SELECT worker_build FROM loom.attempts WHERE instance_id=$1 AND attempt_id=$2",[I,Id]))
    end,Rows).
%% Undelivered notifications written before schema 21 are due at once, Loom's own
%% told from alerts by type, not by what an alert says.
notifications_v20(P,I)->
    Rows=[{<<"n-handler">>,run_failure_handler,pending,{0,true}},{<<"n-undo">>,run_compensation,pending,{0,true}},
        {<<"n-alert">>,run_failed,pending,{0,false}},{<<"n-sent">>,run_compensation,delivered,{null,false}}],
    [begin
        B=loom_pg_records:encode(#notification{id=Id,project_id= <<"d-plain">>,type=T,status=S,at=5,
            content=#{name=> <<"[\"a\",\"run_compensation\"]">>},delivery=#{attempts=>1,next_attempt_unix_ms=>9}}),
        {ok,1}=q(P,"INSERT INTO loom.notifications(instance_id,notification_id,workflow_id,status,payload) VALUES ($1,$2,$3,$4,$5)",
            [I,Id,<<"d-plain">>,atom_to_binary(S),B]),
        {Id,B,Expected}
    end||{Id,T,S,Expected}<-Rows].
notifications_v21(P,I,Rows)->
    lists:foreach(fun({Id,B,Expected})->
        ?assertEqual({ok,[{Id,B}]},read_bytes(P,"notifications","notification_id",I,Id)),
        ?assertMatch({ok,_,[Expected]},q(P,"SELECT due_at_ms,internal FROM loom.notifications WHERE instance_id=$1 AND notification_id=$2",[I,Id]))
    end,Rows).
read_bytes(P,Table,Key,I,Id)->
    {ok,_,Rows}=q(P,["SELECT ",Key,",payload FROM loom.",Table," WHERE instance_id=$1 AND ",Key,"=$2"],[I,Id]),{ok,Rows}.
host_bytes(R)->binary:replace(loom_pg_records:encode(R),<<"fixture_atom">>,<<"unloaded_host_pending_v6_2985729">>).
q(P,S,A)->loom_pg_connection:query(P,S,A).
