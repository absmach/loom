#!/usr/bin/env escript
%%! +S 2:2
%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

-mode(compile).
main([Mode])->
    "1"=os:getenv("LOOM_PG_STAGING_TEST"),
    Root=filename:dirname(filename:dirname(filename:dirname(filename:absname(escript:script_name())))),
    ok=code:add_paths([filename:join([Root,"_build/default/lib",App,"ebin"])||App<-["epgsql","pooler","loom_store","loom_core"]]),
    {ok,_}=application:ensure_all_started(loom_core),
    ok=loom_pg_vocabulary:prepare(),
    C=config(),
    {ok,P}=loom_pg_connection:open(C),
    try run(Mode,P,C) after epgsql:close(P) end.
run("migration-runtime-denied",_,C)->
    Runtime=C#{username=><<"loom_runtime">>,password=>env("LOOM_PG_TEST_RUNTIME_PASSWORD")},
    {ok,R}=loom_pg_connection:open(Runtime),
    try lists:foreach(fun(Sql)->
        {error,forbidden}=loom_pg_connection:query(R,Sql,[])
    end,["UPDATE loom.instances SET activation='ready'",
         "DELETE FROM loom.instances",
         "UPDATE loom.import_receipts SET state='activated'",
         "DELETE FROM loom.import_chunks",
         "SELECT * FROM loom_stage.completion"])
    after epgsql:close(R) end;
run("migration-break-key",P,_)->
    {ok,B}=loom_pg_codec:encode(<<>>),
    {ok,1}=q(P,"UPDATE public.dashboard_host_migration_settings SET payload=$1 WHERE setting_key='receipt_key'",[B]);
run("migration-restore-key",P,_)->
    {ok,Key}=file:read_file(os:getenv("LOOM_PG_MIGRATION_KEY")),32=byte_size(Key),
    {ok,B}=loom_pg_codec:encode(Key),
    {ok,1}=q(P,"UPDATE public.dashboard_host_migration_settings SET payload=$1 WHERE setting_key='receipt_key'",[B]);
run("migration-reset",P,C)->
    <<"loom_pg5_migration_bad">>=maps:get(database,C),
    ok=simple(P,"DROP SCHEMA IF EXISTS loom_stage CASCADE; DROP SCHEMA IF EXISTS loom CASCADE; "
        "DROP TABLE IF EXISTS public.dashboard_host_drafts,public.dashboard_host_submissions,public.dashboard_host_migration_settings;"),
    run("setup",P,C);
run("migration-schema-drift",P,_)->
    ok=simple(P,"ALTER TABLE public.dashboard_host_drafts ADD COLUMN extra text;");
run("migration-schema-restore",P,_)->
    ok=simple(P,"ALTER TABLE public.dashboard_host_drafts DROP COLUMN extra;");
run("migration-barrier-install",P,_)->
    ok=simple(P,"CREATE FUNCTION loom_stage.test_activate_barrier() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN "
        "PERFORM pg_advisory_xact_lock(74219931006); RETURN NEW; END $$;"
        "CREATE TRIGGER activate_barrier BEFORE INSERT ON loom_stage.completion FOR EACH ROW EXECUTE FUNCTION loom_stage.test_activate_barrier();");
run("migration-barrier-wait",P,_)->wait_activation(P,500);
run("migration-barrier-remove",P,_)->
    ok=simple(P,"DROP TRIGGER activate_barrier ON loom_stage.completion; DROP FUNCTION loom_stage.test_activate_barrier();");
run("migration-corrupt-host",P,_)->
    {ok,_}=q(P,"UPDATE loom.effects SET state='altered'",[]);
run("migration-restore-host",P,_)->
    {ok,_,Rows}=q(P,"SELECT namespace,operation_key,payload FROM loom.effects",[]),
    lists:foreach(fun({N,K,B})->{ok,R}=loom_pg_codec:decode(B),
        {ok,1}=q(P,"UPDATE loom.effects SET state=$1 WHERE namespace=$2 AND operation_key=$3",[atom_to_binary(maps:get(outcome,R)),N,K]) end,Rows);
run("migration-corrupt-native",P,_)->
    {ok,_}=q(P,"UPDATE loom.workflows SET revision=revision+1",[]);
run("migration-restore-native",P,_)->
    {ok,_}=q(P,"UPDATE loom.workflows SET revision=revision-1",[]);
run("migration-fingerprint",P,_)->
    {ok,_,Tables}=q(P,"SELECT schemaname,tablename FROM pg_tables WHERE schemaname IN ('loom','loom_stage','public') ORDER BY schemaname,tablename",[]),
    H=lists:foldl(fun({S,T},Acc)->
        {ok,_,Rows}=q(P,["SELECT row_to_json(t)::text FROM ",S,".",T," t ORDER BY row_to_json(t)::text"],[]),
        crypto:hash_update(Acc,term_to_binary({S,T,Rows},[deterministic]))
    end,crypto:hash_init(sha256),Tables),
    io:format("~s~n",[binary:encode_hex(crypto:hash_final(H),lowercase)]);
run("migration-activated",P,_)->
    {ok,_,[{2}]}=q(P,"SELECT count(*) FROM loom.instances WHERE activation='ready' AND owner_epoch=0 AND owner_backend_pid IS NULL",[]),
    {ok,_,[{2}]}=q(P,"SELECT count(*) FROM loom.import_receipts WHERE state='activated'",[]),
    {ok,_,[{1}]}=q(P,"SELECT count(*) FROM loom_stage.completion",[]);
run("semantic-reset",P,C)->
    <<"loom_pg5_semantic_bad">>=maps:get(database,C),
    ok=simple(P,"DROP SCHEMA IF EXISTS loom_stage CASCADE; DROP SCHEMA IF EXISTS loom CASCADE;"),
    run("setup",P,C);
run("semantic-fingerprint",P,_)->
    {ok,_,Tables}=q(P,"SELECT schemaname,tablename FROM pg_tables WHERE schemaname IN ('loom','loom_stage') ORDER BY schemaname,tablename",[]),
    H=lists:foldl(fun({S,T},Acc)->
        {ok,_,Rows}=q(P,["SELECT row_to_json(t)::text FROM ",S,".",T," t ORDER BY row_to_json(t)::text"],[]),
        crypto:hash_update(Acc,term_to_binary({S,T,Rows},[deterministic]))
    end,crypto:hash_init(sha256),Tables),
    io:format("~s~n",[binary:encode_hex(crypto:hash_final(H),lowercase)]);
run("setup",_,C)->
    {ok,#{schema_version:=17}}=loom_pg_migrations:migrate(C),
    ok=loom_pg_migrations:grant_runtime(C,<<"loom_runtime">>);
run("rejected-projection",P,_)->
    {ok,_,[{0}]}=q(P,"SELECT count(*) FROM loom.tasks",[]),
    {ok,_,[{0}]}=q(P,"SELECT count(*) FROM loom.instances WHERE activation<>'importing' OR owner_epoch<>0 OR owner_backend_pid IS NOT NULL",[]);
run("projection-barrier-install",P,_)->
    ok=simple(P,"CREATE FUNCTION loom_stage.test_project_barrier() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN "
        "PERFORM pg_advisory_xact_lock(74219931006); RETURN NEW; END $$;"
        "CREATE TRIGGER project_barrier BEFORE INSERT ON loom_stage.projection_chunks FOR EACH ROW EXECUTE FUNCTION loom_stage.test_project_barrier();");
run("projection-barrier-wait",P,_)->wait_project_blocked(P,500);
run("projection-barrier-remove",P,_)->
    ok=simple(P,"DROP TRIGGER project_barrier ON loom_stage.projection_chunks; DROP FUNCTION loom_stage.test_project_barrier();");
run("empty-projection",P,_)->
    {ok,_,[{0}]}=q(P,"SELECT count(*) FROM loom.workflows",[]),
    {ok,_,[{0}]}=q(P,"SELECT count(*) FROM loom_stage.projection_chunks",[]);
run("verify-projection",P,_)->verify_projection(P);
run("projected-owner-blocked",P,C)->
    {ok,_,Before}=q(P,"SELECT instance_id,activation,owner_epoch,owner_backend_pid FROM loom.instances ORDER BY instance_id",[]),
    process_flag(trap_exit,true),
    Runtime=C#{username=><<"loom_runtime">>,password=>env("LOOM_PG_TEST_RUNTIME_PASSWORD")},
    {ok,Pool}=loom_pg_pool:start(loom_pg5_project_fixture,Runtime),
    try lists:foreach(fun({I,<<"importing">>,0,null})->
        {error,instance_not_ready}=loom_store_pg:open(I,Pool),
        {error,_}=loom_instance:start_link(#{id=>I,storage=>{postgres,Pool}})
    end,Before) after loom_pg_pool:stop(Pool) end,
    {ok,_,Before}=q(P,"SELECT instance_id,activation,owner_epoch,owner_backend_pid FROM loom.instances ORDER BY instance_id",[]);
run("corrupt-native",P,_)->
    {ok,1}=q(P,"UPDATE loom.workflows SET status='altered' WHERE workflow_id=$1",[<<0,"projection-",206,187>>]);
run("restore-native",P,_)->
    {ok,1}=q(P,"UPDATE loom.workflows SET status='suspended' WHERE workflow_id=$1",[<<0,"projection-",206,187>>]);
run("extra-child",P,_)->
    {ok,1}=q(P,"INSERT INTO loom.task_history SELECT instance_id,task_id,2101,payload FROM loom.task_history WHERE task_id=$1 AND ordinal=1",[<<0,"projection-task">>]);
run("remove-child",P,_)->
    {ok,1}=q(P,"DELETE FROM loom.task_history WHERE task_id=$1 AND ordinal=2101",[<<0,"projection-task">>]);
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
wait_project_blocked(_,0)->error(no_blocked_projection);
wait_project_blocked(P,N)->
    {ok,_,[{Count}]}=q(P,"SELECT count(*) FROM pg_stat_activity WHERE wait_event='advisory' AND query LIKE 'INSERT INTO loom_stage.projection_chunks%'",[]),
    case Count of 1->ok;_->timer:sleep(20),wait_project_blocked(P,N-1) end.
verify_projection(P)->
    ok=loom_pg_vocabulary:prepare(),
    %% Independent oracle reads native records directly from the original backup.
    %% No importer decoder or write API participates in the comparison.
    F=fun
        ({loom_scoped_records,{I,T,K},_,R},N)->
            {Table,Keys}=loom_pg_records:table(T),
            Where=lists:join(" AND ",[[Key,"=$",integer_to_list(J)]||{Key,J}<-lists:zip(Keys,lists:seq(2,length(Keys)+1))]),
            {ok,_,[{B}]}=q(P,["SELECT payload FROM loom.",Table," WHERE instance_id=$1 AND ",Where],
                [I|loom_pg_records:key(T,K)]),
            R=hydrate(P,I,loom_pg_records:decode(B)),{[],N+1};
        ({loom_scoped_counters,I,N},Acc)->
            {ok,_,[{N}]}=q(P,"SELECT value FROM loom.counters WHERE instance_id=$1 AND counter_key=$2",[I,<<"sequence">>]),{[],Acc};
        (_,Acc)->{[],Acc}
    end,
    {ok,Oracle}=file:read_file(os:getenv("LOOM_PG_PROJECT_ORACLE")),
    %% Trusted sealed native oracle retained from the pinned source runtime.
    Rows=binary_to_term(Oracle),
    Count=lists:foldl(fun(Row,Acc)->{[],Next}=F(Row,Acc),Next end,0,Rows),
    {ok,_,[{2100}]}=q(P,"SELECT count(*) FROM loom.task_history WHERE task_id=$1",[<<0,"projection-task">>]),
    {ok,_,[{7,true,false}]}=q(P,"SELECT charge_microunits,capacity_held,reconciliation_pending FROM loom.attempts WHERE attempt_id=$1",[<<0,"projection-attempt">>]),
    {ok,_,[{1}]}=q(P,"SELECT count(*) FROM loom.usage_correction_refs WHERE receipt_ref=$1",[<<"correction-ref">>]),
    {ok,_,[{12345}]}=q(P,"SELECT next_due_at_ms FROM loom.workflows WHERE workflow_id=$1",[<<0,"projection-",206,187>>]),
    {ok,_,[{false,123456}]}=q(P,"SELECT enabled,next_due_at_ms FROM loom.workflow_schedules WHERE schedule_id=$1",[<<"schedule">>]),
    {ok,_,[{0}]}=q(P,"SELECT count(*) FROM loom.import_receipts WHERE state<>'importing'",[]),
    false=lists:keymember(mnesia,1,application:which_applications()),
    io:format("Exact original-backup/native-SQL equality: ~b core records; counters, derived fields and paused schedule preserved~n",[Count]).
hydrate(P,I,R) when element(1,R)=:=task->
    case element(9,R) of
        {<<"loom.pg.collection">>,<<"history-v1">>,N}->
            {ok,_,Rows}=q(P,"SELECT ordinal,payload FROM loom.task_history WHERE instance_id=$1 AND task_id=$2 ORDER BY ordinal",[I,element(2,R)]),
            N=length(Rows),true=[J||{J,_}<-Rows]=:=lists:seq(1,N),
            setelement(9,R,[loom_pg_records:decode(B)||{_,B}<-Rows]);
        _->R
    end;
hydrate(P,I,R) when element(1,R)=:=project->
    C=element(6,R),W=maps:get(workflow,C),
    case maps:get(commands,W,undefined) of
        {<<"loom.pg.collection">>,<<"commands-v1">>,N}->
            {ok,_,Rows}=q(P,"SELECT command_id,payload FROM loom.workflow_commands WHERE instance_id=$1 AND workflow_id=$2",[I,element(2,R)]),
            N=length(Rows),Cs=maps:from_list([{K,loom_pg_records:decode(B)}||{K,B}<-Rows]),
            setelement(6,R,C#{workflow:=W#{commands:=Cs}});
        _->R
    end;
hydrate(P,I,R) when element(1,R)=:=execution->
    case element(13,R) of
        {<<"loom.pg.collection">>,<<"attempt-v1">>,N}->
            {ok,_,Rows}=q(P,"SELECT field_key,payload FROM loom.attempt_fields WHERE instance_id=$1 AND attempt_id=$2",[I,element(2,R)]),
            N=length(Rows),setelement(13,R,maps:from_list([{loom_pg_records:decode(K),loom_pg_records:decode(B)}||{K,B}<-Rows]));
        _->R
    end;
hydrate(_,_,R)->R.
wait_activation(_,0)->error(no_blocked_activation);
wait_activation(P,N)->
    {ok,_,[{Count}]}=q(P,"SELECT count(*) FROM pg_stat_activity WHERE wait_event='advisory' AND query LIKE 'INSERT INTO loom_stage.completion%'",[]),
    case Count of 1->ok;_->timer:sleep(20),wait_activation(P,N-1) end.
wait_blocked(_,0)->error(no_blocked_importer);
wait_blocked(P,N)->
    {ok,_,[{Count}]}=q(P,"SELECT count(*) FROM pg_stat_activity WHERE wait_event='advisory' AND query LIKE 'INSERT INTO loom_stage.rows%'",[]),
    case Count of 1->ok;_->timer:sleep(20),wait_blocked(P,N-1) end.
simple(P,Sql)->R=epgsql:squery(P,Sql),Rs=case is_list(R) of true->R;false->[R] end,
    true=lists:all(fun({ok,_,_})->true;({ok,_})->true;(_)->false end,Rs),ok.
q(P,S,A)->case loom_pg_connection:query(P,S,A) of {error,R}->error(R);R->R end.
config()->
    Db=env("LOOM_IMPORT_DATABASE"),true=lists:member(Db,[<<"loom_pg5_migration">>,<<"loom_pg5_migration_bad">>,<<"loom_pg5_semantic">>,<<"loom_pg5_semantic_bad">>,<<"loom_pg5_stage">>,<<"loom_pg5_busy">>,<<"loom_pg5_orphan">>,<<"loom_pg5_unknown">>,<<"loom_pg5_oversize">>]),
    #{host=><<"127.0.0.1">>,port=>list_to_integer(os:getenv("LOOM_PG_TEST_PORT")),database=>Db,
      username=><<"loom_migrator">>,password=>env("LOOM_PG_TEST_MIGRATOR_PASSWORD"),tls=>local,
      statement_timeout_ms=>30000,lock_timeout_ms=>2000,transaction_timeout_ms=>60000}.
env(K)->list_to_binary(os:getenv(K)).
