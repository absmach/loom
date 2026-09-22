-module(loom_pg_engine_tests).
-behaviour(supervisor).
-include_lib("eunit/include/eunit.hrl").
-export([init/1, execute/2, authorize/4]).

init([]) -> {ok, {#{strategy => one_for_one, intensity => 3, period => 10}, []}}.
authorize(execute, _, _, #{lose_owner := Owner}) -> loom_pg_owner:stop(Owner), allow;
authorize(_, _, _, _) -> allow.
execute(Envelope, #{test_pid := Test}) ->
    Input = maps:get(<<"workflow">>, maps:get(input, Envelope)),
    case {maps:get(operation, Envelope), maps:get(<<"mode">>, Input, <<>>)} of
        {<<"fixture.draft">>, <<"wait">>} ->
            Test ! {worker, self(), Envelope}, receive finish -> ok end;
        _ -> ok
    end,
    (maps:with([schema_version, instance_id, scope, workflow_id, task_id, attempt_id,
        operation_id, generation, input_digest], Envelope))#{outcome => completed, output => #{<<"text">> => <<"draft">>}}.

boundary_test() ->
    ?assertMatch({error, #{code := query_limit_exceeded}},
        loom_api:call(fun() -> error({loom_store, query_limit_exceeded}) end)),
    ?assertMatch({error, #{code := unavailable, durability := unknown}},
        loom_api:call(fun() -> error({postgres, commit_unknown}) end)),
    lists:foreach(fun(R) -> ?assertMatch({error, #{code := unavailable}},
        loom_api:call(fun() -> error({postgres, R}) end)) end,
        [owner_lost, stale_owner, pool_timeout, postgres_unavailable, {retry_exhausted, deadlock}]),
    ?assertError({postgres, read_only_transaction}, loom_api:call(fun() -> error({postgres, read_only_transaction}) end)),
    ?assertError(broken_callback, loom_api:call(fun() -> error(broken_callback) end)),
    ?assertMatch({error, invalid_instance_options}, loom_instance:start_link(#{id => <<"bad">>, storage => {postgres, #{}}})),
    ?assertMatch({error, #{code := unavailable}}, loom_query:get(dead_instance, context(), query(<<"x">>))).

postgres_test_() -> case os:getenv("LOOM_PG_ENGINE_TEST") of
    "1" -> {timeout, 120, fun postgres/0}; _ -> [] end.

postgres() ->
    {ok, _} = application:ensure_all_started(loom_core),
    Admin = config("LOOM_PG_TEST_MIGRATOR_PASSWORD", <<"loom_migrator">>),
    {ok, _} = loom_pg_migrations:migrate(Admin),
    ok = loom_pg_migrations:grant_runtime(Admin, <<"loom_runtime">>),
    {ok, Pool} = loom_pg_pool:start(loom_pg_engine_pool, config("LOOM_PG_TEST_RUNTIME_PASSWORD", <<"loom_runtime">>)),
    try
        workflow(Pool),
        owner_loss(Pool, Admin, connection),
        owner_loss(Pool, Admin, process),
        owner_loss(Pool, Admin, authorization),
        service_restart(Pool, Admin)
    after loom_pg_pool:stop(Pool) end.

workflow(Pool) ->
    Options = options(<<"pg-engine-workflow">>, Pool),
    {ok, I} = loom_instance:start_link(Options), unlink(I),
    Command = submission(<<"normal">>, #{}),
    try
        Store = loom_services:store(loom_instance:options(I)),
        ?assertError({postgres, authorization_inside_transaction}, loom_store:transaction(Store, fun() ->
            loom_authorization:check(loom_instance:options(I), submit, context(), #{})
        end)),
        {ok, #{workflow_id := Id}} = loom_control:submit(I, context(), Command),
        S = await_status(I, Id, waiting_for_approval),
        ?assertMatch({ok, #{workflow_id := Id}}, loom_control:submit(I, context(), Command)),
        Gate = (maps:with([gate_id, candidate_digest, evidence_digest, policy_version],
            maps:get(gate, lists:last(maps:get(steps, S)))))#{schema_version => 1, workflow_id => Id, command_id => <<"approve">>,
            expected_revision => maps:get(revision, S), decision => approve,
            receipt_ref => <<"host-approval">>},
        ?assertMatch({ok, _}, loom_control:decide_gate(I, context(), Gate)),
        _ = await_status(I, Id, completed),
        {ok, Events} = loom_query:events(I, context(), (query(Id))#{after_sequence => 0, limit => 100}),
        ?assert(length(maps:get(events, Events)) > 5),
        {ok, Page} = loom_query:list(I, context(), #{schema_version => 1, after_id => <<>>, limit => 10}),
        ?assertEqual([Id], [maps:get(workflow_id, W) || W <- maps:get(workflows, Page)]),
        stop(I),
        {ok, I2} = loom_instance:start_link(Options), unlink(I2),
        try
            _ = await_status(I2, Id, completed),
            ?assertEqual({ok, Events}, loom_query:events(I2, context(), (query(Id))#{after_sequence => 0, limit => 100})),
            ?assertMatch({ok, #{workflow_id := Id}}, loom_control:submit(I2, context(), Command))
        after stop(I2) end
    after stop(I) end.

owner_loss(Pool, Admin, Mode) ->
    Options = options(atom_to_binary(Mode), Pool),
    {ok, Host} = supervisor:start_link(?MODULE, []), unlink(Host),
    Spec = loom_instance:child_spec(Options),
    ?assertEqual(temporary, maps:get(restart, Spec)),
    {ok, I} = supervisor:start_child(Host, Spec),
    try
        {ok, #{workflow_id := Id}} = loom_control:submit(I, context(), submission(<<"interrupted">>, #{<<"mode">> => <<"wait">>})),
        {Worker, Envelope} = receive {worker, P, E} -> {P, E} after 10000 -> error(worker_timeout) end,
        WRef = monitor(process, Worker), IRef = monitor(process, I),
        Store = loom_services:store(loom_instance:options(I)),
        {loom_store_pg, #{owner := Owner, session := Backend, epoch := Epoch}} = Store,
        %% A second owner cannot start while this engine is running.
        ?assertEqual({error, instance_owned}, loom_store_pg:open(maps:get(id, Options), Pool)),
        case Mode of
            connection -> terminate_backend(Admin, Backend);
            process -> exit(Owner, kill);
            authorization ->
                %% Authority can take time: ownership lost during the callback
                %% must be checked before invoking another operation callback.
                Current = loom_instance:options(I),
                Changed = Current#{authorization => #{module => ?MODULE, options => #{lose_owner => Owner}}},
                ?assertError({postgres, owner_lost}, loom_operation:run(Envelope,
                    #{workflow_options => Changed, execution_id => maps:get(attempt_id, Envelope)}))
        end,
        receive {'DOWN', IRef, process, I, shutdown} -> ok after 10000 -> error(instance_survived) end,
        receive {'DOWN', WRef, process, Worker, _} -> ok after 10000 -> error(worker_survived) end,
        %% Temporary host child remains stopped: no automatic epoch reacquisition.
        ?assertEqual([], supervisor:which_children(Host)),
        ?assertMatch({error, #{code := unavailable}}, loom_control:submit(I, context(), submission(<<"rejected">>, #{}))),
        ?assertError({postgres, owner_lost}, loom_store:next_event_id(Store)),
        {ok, I2} = supervisor:start_child(Host, Spec),
        {loom_store_pg, #{epoch := NewEpoch}} = loom_services:store(loom_instance:options(I2)),
        ?assert(NewEpoch > Epoch),
        _ = await_status(I2, Id, suspended),
        receive {worker, _, _} -> error(blind_replay) after 200 -> ok end
    after gen_server:stop(Host, shutdown, 10000) end.

service_restart(Pool, Admin) ->
    {ok, I} = loom_instance:start_link(options(<<"service-restart">>, Pool)), unlink(I),
    try
        Store = loom_services:store(loom_instance:options(I)),
        {loom_store_pg, #{session := Backend}} = Store,
        Old = loom_instance:service(I, loom_capacity_manager),
        exit(Old, kill),
        await(fun() -> case catch loom_instance:service(I, loom_capacity_manager) of
            New when is_pid(New), New =/= Old -> {ok, New}; _ -> false end end),
        ?assert(is_process_alive(I)),
        %% one_for_all service restart must also reinstall the significant guard.
        Ref = monitor(process, I), terminate_backend(Admin, Backend),
        receive {'DOWN', Ref, process, I, shutdown} -> ok after 10000 -> error(guard_not_restarted) end
    after stop(I) end.

terminate_backend(Admin, Backend) ->
    {ok, P} = loom_pg_connection:open(Admin),
    try {ok, _, [{true}]} = loom_pg_connection:query(P, "SELECT pg_terminate_backend($1)", [Backend])
    after epgsql:close(P) end.
stop(I) ->
    case is_process_alive(I) of
        true ->
            {loom_store_pg, #{owner := Owner}} = loom_services:store(loom_instance:options(I)),
            Ref = monitor(process, Owner), gen_server:stop(I, shutdown, 10000),
            receive {'DOWN', Ref, process, Owner, _} -> ok after 5000 -> error(owner_leaked) end;
        false -> ok
    end.
options(Id, Pool) ->
    Entry = #{module => ?MODULE, options => #{test_pid => self()}, effect => read_only},
    #{id => Id, storage => {postgres, Pool}, authorization => #{module => ?MODULE, options => #{}},
      operations => #{{<<"fixture.draft">>, <<"1">>} => Entry, {<<"fixture.review">>, <<"1">>} => Entry}}.
context() -> #{schema_version => 1, scope => #{application => <<"fixture">>, tenant => <<"t">>, resource => <<"doc">>},
    actor => #{id => <<"operator">>, authority_ref => <<"host">>}}.
query(Id) -> #{schema_version => 1, workflow_id => Id}.
submission(Id, Input) ->
    {ok, [D]} = file:consult("test/fixtures/embedded_workflow.term"),
    #{schema_version => 1, command_id => Id, host_run_id => Id, definition => D, input => Input}.
await_status(I, Id, Status) -> await(fun() -> case loom_query:get(I, context(), query(Id)) of
    {ok, #{status := Status} = S} -> {ok, S}; _ -> false end end).
await(Fun) -> await(Fun, 1000).
await(_, 0) -> error(await_timeout);
await(Fun, N) -> case Fun() of {ok, V} -> V; false -> timer:sleep(10), await(Fun, N-1) end.
config(Password, User) -> #{host => <<"127.0.0.1">>, port => list_to_integer(os:getenv("LOOM_PG_TEST_PORT")),
    database => <<"loom_pg3">>, username => User, password => list_to_binary(os:getenv(Password)), tls => local}.
