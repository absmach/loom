%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

-module(loom_pg_foundation_tests).
-include_lib("eunit/include/eunit.hrl").

codec_roundtrip_test() ->
    Values = [undefined,null,true,42,-42,1.25,<<0,255,128>>,#{id => <<0>>,<<"id">> => null},
        {project,<<"w">>,#{nested => [#{result => completed},[],{}]}},
        9007199254740991, -9007199254740991],
    lists:foreach(fun(V) -> {ok,B}=loom_pg_codec:encode(V), ?assertEqual({ok,V},loom_pg_codec:decode(B)) end,Values),
    ?assertEqual(loom_pg_codec:encode(#{a=>1,b=>2}),loom_pg_codec:encode(maps:from_list([{b,2},{a,1}]))),
    %% Brackets, quotes and backslashes inside strings (atom names) never count
    %% toward nesting, however many there are.
    Tricky = [list_to_atom(lists:duplicate(200,$[)), list_to_atom("a\\\"]}{[\\"), list_to_atom("\\"),
        #{list_to_atom(lists:duplicate(200,${)) => [list_to_atom("\"\"")]}],
    {ok,TB}=loom_pg_codec:encode(Tricky), ?assertEqual({ok,Tricky},loom_pg_codec:decode(TB)).
%% A module of the host that this VM never had is a name like any other, and the
%% only atom a stored value can add.
codec_host_module_test() ->
    Pair = fun(K,V) -> iolist_to_binary(["[\"loom-term-v1\",[\"m\",[[\"t\",[[\"a\",\"",K,"\"],[\"a\",\"",V,"\"]]]]]]"]) end,
    lists:foreach(fun({Key,Name}) ->
        ?assertError(badarg,binary_to_existing_atom(Name,utf8)),
        Stored = Pair(atom_to_binary(Key),Name),
        {ok,#{Key := Module} = Value} = loom_pg_codec:decode(Stored),
        ?assertEqual(Name,atom_to_binary(Module)),
        ?assertEqual({ok,Stored},loom_pg_codec:encode(Value))
    end,[{module,<<"Elixir.Gone.Operation742">>},{policy_module,<<"gone_policy_742">>}]),
    ?assertEqual({error,invalid_store_encoding},loom_pg_codec:decode(Pair("status","never_created_loom_pg1_atom_743"))),
    ?assertEqual({error,invalid_store_encoding},loom_pg_codec:decode(Pair("never_created_loom_pg1_atom_743","module"))).
codec_reject_test() ->
    lists:foreach(fun(V) -> ?assertEqual({error,invalid_store_value},loom_pg_codec:encode(V)) end,
        [lists:duplicate(10000,binary:copy(<<0>>,1024)),self(),make_ref(),fun()->ok end,[a|b],binary:copy(<<0>>,4194305),9007199254740992]),
    lists:foreach(fun(B) -> ?assertEqual({error,invalid_store_encoding},loom_pg_codec:decode(B)) end,
        [<<"[\"loom-term-v1\",[\"a\",\"never_created_loom_pg1_atom_742\"]]">>,
         <<"[\"loom-term-v1\",[\"m\",[[\"t\",[[\"i\",1],[\"i\",2]]],[\"t\",[[\"i\",1],[\"i\",3]]]]]]">>,
         <<"[\"loom-term-v2\",[]]">>,binary:copy(<<"[">>,200),term_to_binary({ok,42}),
         %% Unbalanced, or ending inside a string or after an escape.
         <<"[\"loom-term-v1\",[\"i\",1]">>,<<"[\"loom-term-v1\",[\"i\",1]]]">>,<<"[\"loom-term-v1\"">>,<<"[\"a\\">>,
         list_to_binary([lists:duplicate(151,$[),lists:duplicate(151,$])])]).
config_test() ->
    C = #{host => <<"127.0.0.1">>,database => <<"fixture">>,username => <<"u">>,password => <<"secret">>,tls => local},
    {ok,N}=loom_pg_config:validate(C), ?assert(is_function(maps:get(password,N),0)),
    lists:foreach(fun(X)->?assertEqual({error,invalid_postgres_config},loom_pg_config:validate(X)) end,
        [C#{host=><<"remote.example">>},C#{pool_size=>0},C#{ssl=>false},C#{database=><<"x",0>>},C#{port=>70000}]),
    {ok,T}=loom_pg_config:validate(maps:remove(tls,C)),
    Opts=loom_pg_config:connection(T), ?assertEqual(required,maps:get(ssl,Opts)),
    ?assertEqual(verify_peer,proplists:get_value(verify,maps:get(ssl_opts,Opts))).

%% Without TLS on a private network: the host must have only private addresses,
%% and the connection goes to the address checked.
plain_private_test() ->
    C = #{host => <<"10.1.2.3">>,database => <<"fixture">>,username => <<"u">>,password => <<"secret">>,tls => off},
    [?assertMatch({ok,_},loom_pg_config:validate(C#{host=>H})) || H <- [<<"10.1.2.3">>,<<"172.20.0.5">>,
        <<"192.168.1.9">>,<<"127.0.0.1">>,<<"::1">>,<<"fd12::7">>,<<"::ffff:10.0.0.1">>,<<"postgres">>]],
    [?assertEqual({error,invalid_postgres_config},loom_pg_config:validate(C#{host=>H})) || H <- [<<"8.8.8.8">>,
        <<"172.32.0.1">>,<<"169.254.169.254">>,<<"2001:db8::1">>,<<"::ffff:8.8.8.8">>]],
    ?assertEqual({error,invalid_postgres_config},loom_pg_config:validate(C#{cacertfile=>"/dev/null"})),
    {ok,T}=loom_pg_config:validate(C),
    ?assertEqual(#{host=>{10,1,2,3},ssl=>false},maps:with([host,ssl],loom_pg_config:connection(T))),
    {ok,Local}=loom_pg_config:validate(C#{host=><<"localhost">>}),
    ?assert(loom_pg_config:private(maps:get(host,loom_pg_config:connection(Local)))),
    %% A name with no address is unavailable; one that resolves to a public
    %% address is refused when connecting.
    {ok,Nowhere}=loom_pg_config:validate(C#{host=><<"nowhere.loom.invalid">>}),
    ?assertThrow({loom_pg,postgres_unavailable},loom_pg_config:connection(Nowhere)),
    Lookup=inet_db:res_option(lookup),
    try
        ok=inet_db:add_host({8,8,8,8},["public.loom.test"]),
        ok=inet_db:add_host({10,9,9,9},["mixed.loom.test"]),
        ok=inet_db:add_host({0,0,0,0,0,0,0,16#8888},["mixed.loom.test"]),
        ok=inet_db:set_lookup([file]),
        {ok,Public}=loom_pg_config:validate(C#{host=><<"public.loom.test">>}),
        ?assertThrow({loom_pg,postgres_host_not_private},loom_pg_config:connection(Public)),
        {ok,Mixed}=loom_pg_config:validate(C#{host=><<"mixed.loom.test">>}),
        ?assertThrow({loom_pg,postgres_host_not_private},loom_pg_config:connection(Mixed))
    after
        inet_db:set_lookup(Lookup),
        inet_db:del_host({8,8,8,8}), inet_db:del_host({10,9,9,9}), inet_db:del_host({0,0,0,0,0,0,0,16#8888})
    end.

postgres_test_() ->
    case os:getenv("LOOM_PG_TEST_PORT") of false -> []; _ -> {timeout,90,fun postgres/0} end.

postgres() ->
    {ok,_}=application:ensure_all_started(loom_store),
    ShortAdmin=config("LOOM_PG_TEST_MIGRATOR_PASSWORD",<<"loom_migrator">>),
    %% Installation uses the documented default administrative connection profile.
    %% Keep the deliberately short runtime budgets for explicit timeout probes;
    %% four serialized full installations need not all acquire the lock in 500ms.
    Admin=maps:without([statement_timeout_ms,lock_timeout_ms,transaction_timeout_ms],ShortAdmin),
    Runtime=config("LOOM_PG_TEST_RUNTIME_PASSWORD",<<"loom_runtime">>),
    tls_checks(Runtime),
    ?assertEqual({error,schema_unavailable},loom_pg_migrations:check(Admin)),
    ?assertEqual({error,schema_unavailable},loom_pg_pool:start(loom_pg1_test_pool,Admin)),
    migration_rollback(Admin),
    migration_lock_timeout(Admin,ShortAdmin),
    Parent=self(),
    [spawn(fun()->Parent!{migrated,loom_pg_migrations:migrate(Admin)} end)||_<-lists:seq(1,4)],
    [receive {migrated,R}->?assertEqual({ok,#{schema_version=>21}},R) after 20000->error(migration_timeout) end||_<-lists:seq(1,4)],
    ?assertEqual({ok,#{schema_version=>21}},loom_pg_migrations:migrate(Admin)),
    ?assertEqual(ok,loom_pg_migrations:grant_runtime(Admin,<<"loom_runtime">>)),
    ?assertEqual({error,invalid_role},loom_pg_migrations:grant_runtime(Admin,<<"x; DROP SCHEMA loom">>)),
    ?assertEqual({ok,#{schema_version=>21}},loom_pg_migrations:check(Runtime)),
    {ok,P}=loom_pg_connection:open(Runtime), unlink(P),
    %% Without TLS on a private network: a name that resolves to loopback connects.
    {ok,Plain}=loom_pg_connection:open(Runtime#{tls=>off,host=><<"localhost">>}),
    {ok,_,[{1}]}=q(Plain,"SELECT 1"), epgsql:close(Plain),
    ?assertEqual({error,forbidden},q(P,"CREATE TABLE loom.forbidden(id integer)")),
    ?assertEqual({error,forbidden},q(P,"DELETE FROM loom.schema_migrations")),
    ?assertEqual({error,forbidden},q(P,"UPDATE loom.instances SET activation='ready'")),
    ?assertEqual({error,forbidden},q(P,"DELETE FROM loom.instances")),
    ?assertEqual({error,forbidden},q(P,"UPDATE loom.import_receipts SET state='activated'")),
    ?assertEqual({error,forbidden},q(P,"DELETE FROM loom.import_chunks")),
    {ok,Encoded}=loom_pg_codec:encode(#{id=><<0,255>>,result=>undefined}),
    {ok,1}=loom_pg_connection:query(P,"INSERT INTO loom.instances(instance_id,activation,payload) VALUES ($1,'importing',$2)",[<<"fixture">>,Encoded]),
    {ok,_,[{Encoded}]}=q(P,"SELECT payload FROM loom.instances"),
    ?assertEqual({error,statement_timeout},q(P,"SELECT pg_sleep(2)")),
    cancel_check(P,Admin),
    epgsql:close(P),
    {ok,Pool}=loom_pg_pool:start(loom_pg1_test_pool,Runtime#{pool_size=>1,checkout_timeout_ms=>100}),
    try
        pool_checks(Pool),
        ?assertEqual({ok,#{schema_version=>21}},loom_pg_migrations:check(Runtime))
    after loom_pg_pool:stop(Pool) end,
    {ok,A}=loom_pg_connection:open(Admin), unlink(A),
    {ok,[],[]}=q(A,"ALTER TABLE loom.instances ADD COLUMN drift integer"),
    ?assertEqual({error,incompatible_schema},loom_pg_migrations:check(Runtime)),
    ?assertEqual({error,migration_failed},loom_pg_migrations:migrate(Admin)),
    {ok,[],[]}=q(A,"ALTER TABLE loom.instances DROP COLUMN drift"),
    ?assertEqual({ok,#{schema_version=>21}},loom_pg_migrations:check(Runtime)),
    {ok,1}=q(A,"UPDATE loom.schema_migrations SET checksum='tampered' WHERE version=2"),
    ?assertEqual({error,incompatible_schema},loom_pg_migrations:check(Runtime)),
    ?assertEqual({error,migration_failed},loom_pg_migrations:migrate(Admin)),
    {ok,1}=q(A,"UPDATE loom.schema_migrations SET version=999 WHERE version=2"),
    ?assertEqual({error,incompatible_schema},loom_pg_migrations:check(Runtime)),
    epgsql:close(A).

pool_checks(Pool) ->
    wait_pool(Pool,100),
    loom_pg_pool:with_connection(Pool,fun(P)->
        {ok,[],[]}=q(P,"BEGIN"),
        {ok,1}=q(P,"UPDATE loom.instances SET owner_epoch=9"),
        {ok,_,_}=q(P,"SELECT set_config('application_name','leaked',false)"), ok
    end),
    {ok,_,[{0}]}=loom_pg_pool:with_connection(Pool,fun(P)->q(P,"SELECT owner_epoch FROM loom.instances") end),
    {ok,_,[{<<"loom">>}]}=loom_pg_pool:with_connection(Pool,fun(P)->q(P,"SHOW application_name") end),
    ?assertEqual({error,postgres_error},loom_pg_pool:with_connection(Pool,fun(P)->
        q(P,"BEGIN"), q(P,"UPDATE loom.instances SET owner_epoch=12"), q(P,"SELECT 1/0")
    end)),
    {ok,_,[{0}]}=loom_pg_pool:with_connection(Pool,fun(P)->q(P,"SELECT owner_epoch FROM loom.instances") end),
    ?assertExit(normal,loom_pg_pool:with_connection(Pool,fun(P)->
        q(P,"BEGIN"),q(P,"UPDATE loom.instances SET owner_epoch=13"),exit(normal)
    end)),
    wait_pool(Pool,100),
    {ok,_,[{0}]}=loom_pg_pool:with_connection(Pool,fun(P)->q(P,"SELECT owner_epoch FROM loom.instances") end),
    Parent=self(),
    {Borrower,M}=spawn_monitor(fun()->loom_pg_pool:with_connection(Pool,fun(P)->
        q(P,"BEGIN"), q(P,"UPDATE loom.instances SET owner_epoch=17"), Parent!{borrowed,self(),P},
        receive finish->ok end
    end) end),
    receive {borrowed,Borrower,_}->ok after 5000->error(borrow_timeout) end,
    ?assertEqual({error,pool_timeout},loom_pg_pool:with_connection(Pool,fun(_)->error(should_not_run) end)),
    exit(Borrower,kill), receive {'DOWN',M,process,Borrower,_}->ok after 5000->error(down_timeout) end,
    wait_pool(Pool,100),
    {ok,_,[{0}]}=loom_pg_pool:with_connection(Pool,fun(P)->q(P,"SELECT owner_epoch FROM loom.instances") end),
    _=loom_pg_pool:with_connection(Pool,fun(P)->q(P,"SELECT pg_terminate_backend(pg_backend_pid())") end),
    wait_pool(Pool,100),
    {ok,_,[{false}]}=loom_pg_pool:with_connection(Pool,fun(P)->q(P,"SELECT current_setting('synchronous_commit') <> 'on'") end).
wait_pool(_,0)->error(pool_recovery_timeout);
wait_pool(Pool,N)->case loom_pg_pool:with_connection(Pool,fun(P)->q(P,"SELECT 1") end) of
    {ok,_,[{1}]}->ok; _->timer:sleep(25),wait_pool(Pool,N-1) end.
q(P,S)->loom_pg_connection:query(P,S,[]).
config(PasswordVar,User)->#{host=><<"127.0.0.1">>,port=>list_to_integer(os:getenv("LOOM_PG_TEST_PORT")),
    database=><<"loom_pg1">>,username=>User,password=>list_to_binary(os:getenv(PasswordVar)),tls=>local,
    statement_timeout_ms=>750,lock_timeout_ms=>500,transaction_timeout_ms=>5000}.

tls_checks(Runtime) ->
    TLS = Runtime#{tls=>verify,host=><<"localhost">>,cacertfile=>os:getenv("LOOM_PG_TEST_CA")},
    {ok,P}=loom_pg_connection:open(TLS), unlink(P),
    {ok,_,[{true}]}=q(P,"SELECT ssl FROM pg_stat_ssl WHERE pid=pg_backend_pid()"),
    epgsql:close(P),
    %% The leaf certificate has DNS:localhost only, not the loopback IP SAN.
    ?assertEqual({error,postgres_unavailable},loom_pg_connection:open(TLS#{host=><<"127.0.0.1">>})),
    ?assertEqual({error,postgres_unavailable},loom_pg_connection:open(maps:remove(cacertfile,TLS))).

migration_rollback(Admin) ->
    {ok,P}=loom_pg_connection:open(Admin),
    {ok,[],[]}=q(P,"CREATE SCHEMA loom"),
    {ok,[],[]}=q(P,"CREATE TABLE loom.tasks(collision integer)"),
    ?assertEqual({error,migration_failed},loom_pg_migrations:migrate(Admin)),
    {ok,_,[{null}]}=q(P,"SELECT to_regclass('loom.instances')"),
    {ok,_,[{null}]}=q(P,"SELECT to_regclass('loom.schema_migrations')"),
    {ok,[],[]}=q(P,"DROP SCHEMA loom CASCADE"),
    epgsql:close(P).

migration_lock_timeout(Admin,ShortAdmin) ->
    {ok,P}=loom_pg_connection:open(Admin),
    try
        {ok,[],[]}=q(P,"BEGIN"),
        {ok,_,_}=q(P,"SELECT pg_advisory_xact_lock(74219931001)"),
        ?assertEqual({error,migration_failed},loom_pg_migrations:migrate(ShortAdmin)),
        {ok,_,[{null}]}=q(P,"SELECT to_regclass('loom.schema_migrations')")
    after
        _=q(P,"ROLLBACK"),
        epgsql:close(P)
    end.

cancel_check(P,Admin) ->
    {ok,_,[{Pid}]}=q(P,"SELECT pg_backend_pid()"),
    {ok,Observer}=loom_pg_connection:open(Admin),
    Parent=self(),spawn(fun()->Parent!{cancelled,q(P,"SELECT pg_sleep(2)")} end),
    await_sleep(Observer,Pid,100),
    ok=epgsql:cancel(P),
    receive {cancelled,Result}->?assertEqual({error,statement_timeout},Result)
    after 2000->error(cancel_timeout) end,
    {ok,_,[{1}]}=q(P,"SELECT 1"),
    epgsql:close(Observer).
await_sleep(_,_,0)->error(query_start_timeout);
await_sleep(P,Pid,N)->
    case loom_pg_connection:query(P,"SELECT state,query FROM pg_stat_activity WHERE pid=$1",[Pid]) of
        {ok,_,[{<<"active">>,<<"SELECT pg_sleep(2)">>}]}->ok;
        _->timer:sleep(5),await_sleep(P,Pid,N-1)
    end.
