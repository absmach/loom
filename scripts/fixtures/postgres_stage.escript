#!/usr/bin/env escript
%%! +S 2:2
-mode(compile).
main([Mode])->
    "1"=os:getenv("LOOM_PG_STAGING_TEST"),
    Root=filename:dirname(filename:dirname(filename:dirname(filename:absname(escript:script_name())))),
    ok=code:add_paths(filelib:wildcard(filename:join(Root,"_build/default/lib/*/ebin"))),
    {ok,_}=application:ensure_all_started(loom_core),
    C=config(),
    {ok,P}=loom_pg_connection:open(C),
    try run(Mode,P,C) after epgsql:close(P) end.
run("setup",_,C)->
    {ok,#{schema_version:=8}}=loom_pg_migrations:migrate(C),
    ok=loom_pg_migrations:grant_runtime(C,<<"loom_runtime">>);
run("host-table",P,_)->
    ok=simple(P,"CREATE TABLE public.unrelated_host (id integer PRIMARY KEY); INSERT INTO public.unrelated_host VALUES (1);");
run("host-preserved",P,_)->
    {ok,_,[{1}]}=q(P,"SELECT id FROM public.unrelated_host",[]),
    {ok,_,_}=q(P,"DROP TABLE public.unrelated_host",[]);
run("busy",P,_)->
    {ok,B}=loom_pg_codec:encode(#{}),
    {ok,1}=q(P,"INSERT INTO loom.instances(instance_id,activation,payload) VALUES ($1,'ready',$2)",[<<"unrelated">>,B]);
run("blocked-owner",P,C)->
    process_flag(trap_exit,true),
    Runtime=C#{username=><<"loom_runtime">>,password=>env("LOOM_PG_TEST_RUNTIME_PASSWORD")},
    {ok,Pool}=loom_pg_pool:start(loom_pg5_staging_fixture,Runtime),
    try
        {ok,_,Is}=q(P,"SELECT instance_id FROM loom.instances ORDER BY instance_id",[]),
        2=length(Is),
        lists:foreach(fun({I})->
            {error,instance_not_ready}=loom_store_pg:open(I,Pool),
            {error,_}=loom_instance:start_link(#{id=>I,storage=>{postgres,Pool}})
        end,Is),
        {ok,_,[{0}]}=q(P,"SELECT count(*) FROM loom.capacity_controls",[]),
        {ok,_,[{0}]}=q(P,"SELECT count(*) FROM loom.workflows",[]),
        {ok,_,[{0}]}=q(P,"SELECT count(*) FROM loom.counters",[]),
        {ok,_,[{0}]}=q(P,"SELECT count(*) FROM loom.instances WHERE owner_epoch<>0 OR activation<>'importing'",[]),
        {ok,RP}=loom_pg_connection:open(Runtime),
        {error,forbidden}=loom_pg_connection:query(RP,"SELECT * FROM loom_stage.rows",[]),
        epgsql:close(RP),
        io:format("Both instance owners refused; no workflows, controls or counters initialized~n")
    after loom_pg_pool:stop(Pool) end;
run("barrier-install",P,_)->
    ok=simple(P,"CREATE FUNCTION loom_stage.test_barrier() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN "
        "IF NEW.row_number=1 THEN PERFORM pg_advisory_xact_lock(74219931006); END IF; RETURN NEW; END $$;"
        "CREATE TRIGGER fixture_barrier BEFORE INSERT ON loom_stage.rows FOR EACH ROW EXECUTE FUNCTION loom_stage.test_barrier();");
run("barrier-hold",P,_)->
    {ok,_,_}=q(P,"SELECT pg_advisory_lock(74219931006)",[]),
    io:format("BARRIER HELD~n"),receive stop->ok after 120000->error(barrier_timeout) end;
run("barrier-wait",P,_)->wait_blocked(P,500);
run("barrier-remove",P,_)->
    ok=simple(P,"DROP TRIGGER fixture_barrier ON loom_stage.rows; DROP FUNCTION loom_stage.test_barrier();");
run("empty-chunks",P,_)->
    {ok,_,[{0}]}=q(P,"SELECT count(*) FROM loom_stage.rows",[]),
    {ok,_,[{0}]}=q(P,"SELECT count(*) FROM loom_stage.chunks",[]);
run("verify-bytes",P,_)->
    Bundle=os:getenv("LOOM_PG_STAGE_BUNDLE"),
    {ok,B}=file:read_file(filename:join(Bundle,"manifest.json")),M=json:decode(B),
    Cs=maps:get(<<"chunks">>,M),
    lists:foreach(fun({N,Desc})->
        {ok,Original}=file:read_file(filename:join(Bundle,binary_to_list(maps:get(<<"name">>,Desc)))),
        {ok,_,Rows}=q(P,"SELECT payload FROM loom_stage.rows WHERE chunk_number=$1 ORDER BY row_number",[N]),
        Original=iolist_to_binary([R||{R}<-Rows])
    end,lists:zip(lists:seq(0,length(Cs)-1),Cs)),
    io:format("Every staged byte matches the verified archive~n");
run("extra-grant",P,_)->
    {ok,_,_}=q(P,"GRANT USAGE ON SCHEMA loom_stage TO loom_runtime",[]);
run("remove-grant",P,_)->
    {ok,_,_}=q(P,"REVOKE USAGE ON SCHEMA loom_stage FROM loom_runtime",[]);
run("alter-schema",P,_)->
    {ok,_,_}=q(P,"ALTER TABLE loom_stage.rows ADD COLUMN unexpected integer",[]);
run("corrupt-row",P,_)->
    {ok,1}=q(P,"UPDATE loom_stage.rows SET payload=$1 WHERE chunk_number=0 AND row_number=0",[<<"altered\n">>]).
wait_blocked(_,0)->error(no_blocked_importer);
wait_blocked(P,N)->
    {ok,_,[{Count}]}=q(P,"SELECT count(*) FROM pg_stat_activity WHERE wait_event='advisory' AND query LIKE 'INSERT INTO loom_stage.rows%'",[]),
    case Count of 1->ok;_->timer:sleep(20),wait_blocked(P,N-1) end.
simple(P,Sql)->R=epgsql:squery(P,Sql),Rs=case is_list(R) of true->R;false->[R] end,
    true=lists:all(fun({ok,_,_})->true;({ok,_})->true;(_)->false end,Rs),ok.
q(P,S,A)->case loom_pg_connection:query(P,S,A) of {error,R}->error(R);R->R end.
config()->
    Db=env("LOOM_IMPORT_DATABASE"),true=lists:member(Db,[<<"loom_pg5_stage">>,<<"loom_pg5_busy">>]),
    #{host=><<"127.0.0.1">>,port=>list_to_integer(os:getenv("LOOM_PG_TEST_PORT")),database=>Db,
      username=><<"loom_migrator">>,password=>env("LOOM_PG_TEST_MIGRATOR_PASSWORD"),tls=>local,
      statement_timeout_ms=>30000,lock_timeout_ms=>2000,transaction_timeout_ms=>60000}.
env(K)->list_to_binary(os:getenv(K)).
