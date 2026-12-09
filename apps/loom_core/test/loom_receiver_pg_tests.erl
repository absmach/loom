%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

-module(loom_receiver_pg_tests).
-include_lib("eunit/include/eunit.hrl").

postgres_test_() -> case os:getenv("LOOM_PG_OUTBOX_TEST") of
    "1" -> {setup, fun setup/0, fun cleanup/1, fun(Pools) ->
        [{Name, {timeout, 30, fun() -> Fun(Pools) end}} || {Name, Fun} <- [
            {"durable identity and pinned effect lifecycle", fun lifecycle/1},
            {"concurrent open converges on one identity", fun concurrent_open/1},
            {"missing and replaced identities fail closed", fun replacement/1},
            {"identity replacement waits for completion", fun locked_identity/1},
            {"unbound handles cannot bypass receiver pinning", fun unbound/1},
            {"populated namespaces cannot be rebranded", fun populated/1},
            {"independent databases have distinct identities", fun independent/1},
            {"schema 7 upgrade preserves receipts without inventing identity", fun upgrade/1},
            {"uncertain identity creation keeps the committed ID", fun unknown_open/1}]]
    end}; _ -> [] end.
setup() ->
    {ok, _} = application:ensure_all_started(loom_core),
    {ok, Pool} = loom_pg_pool:start(loom_receiver_test_pool, loom_outbox_pg_tests:runtime(<<"loom_pg4_receiver">>)),
    {ok, Other} = loom_pg_pool:start(loom_receiver_other_pool, loom_outbox_pg_tests:runtime(<<"loom_pg4_sender">>)),
    {Pool, Other}.
cleanup({Pool, Other}) -> loom_pg_pool:stop(Pool), loom_pg_pool:stop(Other).
open(Pool, NS) -> {ok, H} = loom_effects_pg:open_receiver(Pool, NS, 10), H.
identity(H) -> {ok, Id} = loom_effects_pg:receiver_identity(H), Id.
envelope(Id) -> loom_outbox_pg_tests:envelope(Id).

lifecycle({Pool, _}) ->
    H = open(Pool, <<"identity-lifecycle">>), Id = identity(H),
    ?assertMatch(<<"receiver-", _:32/binary>>, Id), E = envelope(<<"identity-lifecycle">>),
    {ok, _} = loom_effects_pg:accept(H, E),
    {ok, Done} = loom_effects_pg:complete(H, E, fun(_) -> #{<<"saved">> => true} end),
    ?assertEqual({ok, Done}, loom_effects_pg:inspect(H, E)),
    ?assertEqual({ok, Done}, loom_effects_pg:cancel(H, E)),
    ?assertEqual({ok, Done}, loom_effects_pg:fence(H, E)),
    {ok, Fresh} = loom_pg_pool:start(loom_receiver_reopen_pool, loom_outbox_pg_tests:runtime(<<"loom_pg4_receiver">>)),
    try
        Reopened = open(Fresh, <<"identity-lifecycle">>),
        ?assertEqual(Id, identity(Reopened)),
        ?assertEqual({ok, Done}, loom_effects_pg:complete(Reopened, E, fun(_) -> error(replayed) end))
    after loom_pg_pool:stop(Fresh) end,
    ?assertEqual({error, incompatible_namespace}, loom_effects_pg:open_receiver(Pool, <<"identity-lifecycle">>, 11)).

concurrent_open({Pool, _}) ->
    Parent = self(), Ref = make_ref(),
    Jobs = [spawn_monitor(fun() -> receive go -> ok end,
        Parent ! {Ref, identity(open(Pool, <<"identity-race">>))} end) || _ <- lists:seq(1, 4)],
    [P ! go || {P, _} <- Jobs],
    Ids = [receive {Ref, Id} -> Id after 5000 -> error(open_timeout) end || _ <- Jobs],
    ?assertEqual(1, length(lists:usort(Ids))),
    [receive {'DOWN', M, process, P, normal} -> ok after 1000 -> error(worker_failed) end || {P, M} <- Jobs].

replacement({Pool, _}) ->
    NS = <<"identity-replaced">>, H = open(Pool, NS), E = envelope(NS),
    {ok, A} = loom_effects_pg:accept(H, E),
    Id = identity(H), NewId = <<"receiver-11111111111111111111111111111111">>,
    mutate(Pool, "UPDATE loom.receiver_identities SET receiver_id=$2 WHERE namespace=$1", [NS, NewId]),
    assert_blocked(H, E, receiver_changed),
    New = open(Pool, NS), ?assertEqual(NewId, identity(New)),
    ?assertEqual({ok, A}, loom_effects_pg:inspect(New, E)),
    mutate(Pool, "DELETE FROM loom.receiver_identities WHERE namespace=$1", [NS]),
    assert_blocked(New, E, receiver_identity_missing),
    ?assertEqual({error, receiver_identity_missing}, loom_effects_pg:open_receiver(Pool, NS, 10)),
    %% Administrative restore of the original ID restores access to original evidence.
    mutate(Pool, "INSERT INTO loom.receiver_identities(namespace,receiver_id) VALUES($1,$2)", [NS, Id]),
    ?assertEqual({ok, A}, loom_effects_pg:inspect(H, E)),
    assert_blocked(New, E, receiver_changed).
assert_blocked(H, E, Code) ->
    ?assertEqual({error, Code}, loom_effects_pg:receiver_identity(H)),
    [ ?assertEqual({error, Code}, apply(loom_effects_pg, Action, [H, E])) || Action <- [accept, inspect, cancel, fence]],
    ?assertEqual({error, Code}, loom_effects_pg:complete(H, E, fun(_) -> error(invoked) end)).

locked_identity({Pool, _}) ->
    NS = <<"identity-lock">>, H = open(Pool, NS), E = envelope(NS), {ok, _} = loom_effects_pg:accept(H, E),
    Parent = self(), Ref = make_ref(),
    {P, M} = spawn_monitor(fun() -> Parent ! {Ref, loom_effects_pg:complete(H, E, fun(_) ->
        Parent ! {Ref, locked}, receive release -> 0 end end)} end),
    receive {Ref, locked} -> ok after 5000 -> error(lock_timeout) end,
    %% A direct administrative replacement cannot slip between pin verification
    %% and business-write/receipt commit, even without using helper namespace locks.
    {ok, Conn} = loom_pg_connection:open(loom_outbox_pg_tests:runtime(<<"loom_pg4_receiver">>)),
    try
        {ok, _, _} = loom_pg_connection:query(Conn, "SELECT set_config('lock_timeout','50',false)", []),
        ?assertEqual({error, lock_timeout}, loom_pg_connection:query(Conn,
            "UPDATE loom.receiver_identities SET receiver_id='receiver-22222222222222222222222222222222' WHERE namespace=$1", [NS]))
    after epgsql:close(Conn), P ! release end,
    receive {Ref, R} -> ?assertMatch({ok, #{outcome := completed}}, R) after 5000 -> error(completion_timeout) end,
    receive {'DOWN', M, process, P, normal} -> ok after 1000 -> error(worker_failed) end.

unbound({Pool, _}) ->
    NS = <<"identity-unbound">>, {ok, Local} = loom_effects_pg:open(Pool, NS, 10),
    H = open(Pool, NS), _ = identity(H), E = envelope(NS),
    ?assertEqual({error, receiver_identity_required}, loom_effects_pg:open(Pool, NS, 10)),
    [ ?assertEqual({error, receiver_identity_required}, apply(loom_effects_pg, A, [Local, E])) || A <- [accept, inspect, cancel, fence]],
    ?assertEqual({error, receiver_identity_required}, loom_effects_pg:complete(Local, E, fun(_) -> error(invoked) end)),
    ?assertEqual({error, invalid_handle}, loom_effects_pg:receiver_identity(Local)).

populated({Pool, _}) ->
    NS = <<"identity-populated">>, {ok, H} = loom_effects_pg:open(Pool, NS, 10),
    E = envelope(NS), {ok, A} = loom_effects_pg:accept(H, E),
    ?assertEqual({error, receiver_identity_missing}, loom_effects_pg:open_receiver(Pool, NS, 10)),
    ?assertEqual({ok, A}, loom_effects_pg:inspect(H, E)),
    %% Even a corrupt zero count must not permit relabelling a retained receipt.
    mutate(Pool, "UPDATE loom.effect_namespaces SET retained_count=0 WHERE namespace=$1", [NS]),
    ?assertEqual({error, receiver_identity_missing}, loom_effects_pg:open_receiver(Pool, NS, 10)).

independent({Pool, Other}) ->
    Id = identity(open(Pool, <<"identity-independent">>)),
    OtherId = identity(open(Other, <<"identity-independent">>)),
    ?assertNotEqual(Id, OtherId).

upgrade(_) ->
    Runtime = (loom_outbox_pg_tests:runtime(<<"loom_pg4_identity_upgrade">>)),
    Admin = Runtime#{username => <<"loom_migrator">>, password => list_to_binary(os:getenv("LOOM_PG_TEST_MIGRATOR_PASSWORD"))},
    ?assertEqual({ok, #{schema_version => 7}}, loom_pg_migrations:migrate(Admin, 7)),
    {ok, Conn} = loom_pg_connection:open(Admin),
    Bytes = <<"existing-receipt-bytes">>,
    try
        {ok, 1} = loom_pg_connection:query(Conn, "INSERT INTO loom.effect_namespaces(namespace,capacity,retained_count) VALUES($1,10,1)", [<<"legacy">>]),
        {ok, 1} = loom_pg_connection:query(Conn, "INSERT INTO loom.effects(namespace,operation_key,binding,state,payload) VALUES($1,$2,$3,'running',$4)",
            [<<"legacy">>, <<"key">>, <<"binding">>, Bytes]),
        ?assertEqual({error, incompatible_schema}, loom_pg_pool:start(loom_receiver_upgrade_pool, Admin)),
        ?assertEqual({ok, #{schema_version => 21}}, loom_pg_migrations:migrate(Admin)),
        ok = loom_pg_migrations:grant_runtime(Admin, <<"loom_runtime">>),
        {ok, _, [{Bytes}]} = loom_pg_connection:query(Conn, "SELECT payload FROM loom.effects WHERE namespace=$1", [<<"legacy">>]),
        {ok, _, [{0}]} = loom_pg_connection:query(Conn, "SELECT count(*) FROM loom.receiver_identities", []),
        {ok, Pool} = loom_pg_pool:start(loom_receiver_upgrade_pool, Runtime),
        try
            ?assertEqual({error, receiver_identity_missing}, loom_effects_pg:open_receiver(Pool, <<"legacy">>, 10)),
            _ = identity(open(Pool, <<"fresh">>))
        after loom_pg_pool:stop(Pool) end
    after epgsql:close(Conn) end.

unknown_open({Pool, _}) ->
    Config = (loom_outbox_pg_tests:runtime(<<"loom_pg4_receiver">>))#{port => list_to_integer(os:getenv("LOOM_PG_OUTBOX_PROXY_PORT"))},
    {ok, Proxied} = loom_pg_pool:start(loom_receiver_proxy_pool, Config),
    %% The fault proxy's fixed marker appears in the bound namespace bytes.
    NS = base64:encode(<<"loom_pg3_hold_commit_reply">>),
    try
        loom_outbox_pg_tests:unknown(fun() -> loom_outbox_pg_tests:fault(arm), loom_effects_pg:open_receiver(Proxied, NS, 10) end),
        {ok, Id} = loom_pg_host_tx:run(Pool, fun(Tx) ->
            {ok, _, [{Stored}]} = loom_pg_host_tx:query(Tx, "SELECT receiver_id FROM loom.receiver_identities WHERE namespace=$1", [NS]), Stored end),
        ?assertEqual(Id, identity(open(Pool, NS))),
        ?assertEqual(Id, identity(open(Proxied, NS)))
    after loom_pg_pool:stop(Proxied) end.
mutate(Pool, SQL, Params) -> {ok, {ok, 1}} = loom_pg_host_tx:run(Pool, fun(Tx) -> loom_pg_host_tx:query(Tx, SQL, Params) end), ok.
