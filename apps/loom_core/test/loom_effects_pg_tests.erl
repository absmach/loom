%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

-module(loom_effects_pg_tests).
-include_lib("eunit/include/eunit.hrl").

postgres_test_() -> case os:getenv("LOOM_PG_EFFECTS_TEST") of
    "1" -> {setup, fun setup/0, fun loom_pg_pool:stop/1, fun(Pool) ->
        [{Name, {timeout, 30, fun() -> Fun(Pool) end}} || {Name, Fun} <- [
            {"atomic receipt and duplicate completion", fun atomic/1},
            {"callback failures roll back host writes", fun rollback/1},
            {"transaction context boundaries", fun contexts/1},
            {"bindings, scope and namespace capacity", fun bindings/1},
            {"cancellation and admission races", fun races/1},
            {"expired deadlines and pre-delivery fences", fun deadlines/1},
            {"borrower death rolls back partial effects", fun borrower_death/1},
            {"lost commit acknowledgement is never replayed", fun lost_commit/1},
            {"pool reopen retains receipts", fun reopen/1}]]
    end}; _ -> [] end.

setup() ->
    {ok, _} = application:ensure_all_started(loom_core),
    Admin = config("LOOM_PG_TEST_MIGRATOR_PASSWORD", <<"loom_migrator">>),
    {ok, _} = loom_pg_migrations:migrate(Admin),
    ok = loom_pg_migrations:grant_runtime(Admin, <<"loom_runtime">>),
    {ok, P} = loom_pg_connection:open(Admin),
    try
        {ok, _, _} = loom_pg_connection:query(P, "CREATE TABLE public.host_values(key bytea PRIMARY KEY, value integer NOT NULL)", []),
        {ok, _, _} = loom_pg_connection:query(P, "GRANT SELECT,INSERT,UPDATE,DELETE ON public.host_values TO loom_runtime", [])
    after epgsql:close(P) end,
    {ok, Pool} = loom_pg_pool:start(loom_pg_effect_pool, runtime()), Pool.

atomic(Pool) ->
    H = open(Pool, <<"atomic">>, 10), E = envelope(<<"atomic">>),
    ?assertEqual({error, not_found}, loom_effects_pg:inspect(H, E)),
    ?assertEqual({error, not_found}, loom_effects_pg:cancel(H, E)),
    ?assertEqual({error, not_found}, loom_effects_pg:complete(H, E, fun(_) -> error(invoked) end)),
    {ok, A} = loom_effects_pg:accept(H, E),
    ?assertEqual({ok, A}, loom_effects_pg:accept(H, E)),
    {ok, D = #{outcome := completed}} = loom_effects_pg:complete(H, E, fun(Tx) -> write(Tx, <<"atomic">>), #{<<"saved">> => true} end),
    ?assertEqual([{1}], read(Pool, <<"atomic">>)),
    ?assertEqual({ok, D}, loom_effects_pg:complete(H, E, fun(_) -> error(replayed) end)),
    ?assertEqual({ok, D}, loom_effects_pg:cancel(H, E)),
    ?assertEqual({ok, D}, loom_effects_pg:fence(H, E)),
    ?assertEqual({ok, D}, loom_effects_pg:inspect(H, E)),
    Twice = envelope(<<"duplicate-completion">>), {ok, _} = loom_effects_pg:accept(H, Twice),
    [First, Second] = concurrent([fun() -> loom_effects_pg:complete(H, Twice,
        fun(Tx) -> write(Tx, <<"duplicate-completion">>), 0 end) end || _ <- [1, 2]]),
    ?assertMatch({ok, #{outcome := completed}}, First),
    ?assertEqual(First, Second),
    ?assertEqual([{1}], read(Pool, <<"duplicate-completion">>)).

rollback(Pool) ->
    H = open(Pool, <<"rollback">>, 10), E = envelope(<<"rollback">>),
    {ok, A} = loom_effects_pg:accept(H, E),
    lists:foreach(fun({Expected, Fun}) ->
        ?assertEqual({error, Expected}, loom_effects_pg:complete(H, E, fun(Tx) -> write(Tx, <<"rollback">>), Fun(Tx) end)),
        ?assertEqual([], read(Pool, <<"rollback">>)),
        ?assertEqual({ok, A}, loom_effects_pg:inspect(H, E))
    end, [{transaction_failed, fun(_) -> error(private_details) end},
        {invalid_output, fun(_) -> self() end},
        {invalid_output, fun(_) -> binary:copy(<<"x">>, 5000) end},
        {invalid_statement, fun(Tx) -> loom_effects_pg:query(Tx, "COMMIT", []) end},
        {invalid_transaction_context, fun(Tx) -> rescued(fun() -> loom_effects_pg:query(Tx, not_sql, []) end), 0 end},
        {postgres_error, fun(Tx) -> loom_effects_pg:query(Tx, "SELECT 1/0", []) end},
        {invalid_transaction_context, fun(Tx) -> rescued(fun() -> loom_effects_pg:query(Tx, "SELECT 1/0", []) end), 0 end}]).

contexts(Pool) ->
    H = open(Pool, <<"contexts">>, 10), E = envelope(<<"contexts">>),
    {ok, _} = loom_effects_pg:accept(H, E),
    ?assertEqual({error, invalid_callback}, loom_effects_pg:complete(H, E, fun() -> 0 end)),
    {ok, Store} = loom_store_pg:open(<<"effect-nesting">>, Pool),
    try
        ?assertEqual({error, nested_transaction}, loom_store:transaction(Store, fun() -> loom_effects_pg:accept(H, E) end)),
        {ok, _} = loom_effects_pg:complete(H, E, fun(Tx) ->
            erlang:put(escaped_context, Tx),
            ?assert(loom_pg_tx:active()),
            ?assertEqual({error, nested_transaction}, loom_effects_pg:inspect(H, E)),
            ?assertError({postgres, incompatible_transaction}, loom_store:transaction(Store, fun() -> error(invoked) end)),
            Parent = self(), Ref = make_ref(),
            spawn(fun() -> Parent ! {Ref, rescued(fun() -> loom_effects_pg:query(Tx, "SELECT 1", []) end)} end),
            receive {Ref, R} -> ?assertEqual({loom_host_transaction, invalid_transaction_context}, R)
            after 1000 -> error(context_timeout) end,
            0
        end),
        Tx = erlang:erase(escaped_context),
        ?assertThrow({loom_host_transaction, invalid_transaction_context}, loom_effects_pg:query(Tx, "SELECT 1", [])),
        E2 = envelope(<<"stale-context">>), {ok, _} = loom_effects_pg:accept(H, E2),
        ?assertEqual({error, invalid_transaction_context}, loom_effects_pg:complete(H, E2, fun(NewTx) ->
            write(NewTx, <<"stale-context">>), rescued(fun() -> loom_effects_pg:query(Tx, "SELECT 1", []) end), 0 end)),
        ?assertEqual([], read(Pool, <<"stale-context">>))
    after loom_store_pg:close(Store) end.

bindings(Pool) ->
    H = open(Pool, <<"bindings">>, 10), E = envelope(<<"bindings">>),
    {ok, _} = loom_effects_pg:accept(H, E),
    [begin
        ?assertEqual({error, binding_conflict}, loom_effects_pg:accept(H, Changed)),
        ?assertEqual({error, binding_conflict}, loom_effects_pg:fence(H, Changed)),
        ?assertEqual({error, binding_conflict}, loom_effects_pg:complete(H, Changed, fun(_) -> error(invoked) end))
    end || Changed <- [E#{generation => 2}, E#{attempt_id => <<"other">>}, E#{operation_version => <<"2">>},
        E#{deadline_unix_ms => 1}, E#{max_output_bytes => 8192}]],
    Other = E#{scope => (maps:get(scope, E))#{tenant => <<"other">>}},
    ?assertEqual({error, not_found}, loom_effects_pg:inspect(H, Other)),
    ?assertMatch({ok, _}, loom_effects_pg:accept(H, Other)),
    ?assertEqual({error, invalid_input_digest}, loom_effects_pg:accept(H, E#{input => #{}})),
    B = open(Pool, <<"bounded">>, 1),
    {ok, C} = loom_effects_pg:fence(B, E),
    ?assertEqual({ok, C}, loom_effects_pg:accept(B, E)),
    ?assertEqual({error, capacity_exhausted}, loom_effects_pg:accept(B, Other)),
    ?assertEqual({error, capacity_exhausted}, loom_effects_pg:fence(B, Other)),
    ?assertEqual({error, incompatible_namespace}, loom_effects_pg:open(Pool, <<"bounded">>, 2)),
    ?assertEqual({error, not_found}, loom_effects_pg:inspect(H, envelope(<<"missing">>))),
    Isolated = open(Pool, <<"isolated">>, 10),
    ?assertEqual({error, not_found}, loom_effects_pg:inspect(Isolated, E)),
    ?assertMatch({ok, #{outcome := running}}, loom_effects_pg:accept(Isolated, E)).

races(Pool) ->
    H = open(Pool, <<"races">>, 50),
    [begin
        Id = <<"race-", (integer_to_binary(N))/binary>>, E = envelope(Id),
        {ok, _} = loom_effects_pg:accept(H, E),
        [A, B] = concurrent([fun() -> loom_effects_pg:complete(H, E, fun(Tx) -> write(Tx, Id), 0 end) end,
            fun() -> loom_effects_pg:cancel(H, E) end]),
        ?assertEqual(A, B), {ok, Result} = A,
        Expected = case maps:get(outcome, Result) of completed -> [{1}]; cancelled -> [] end,
        ?assertEqual(Expected, read(Pool, Id))
    end || N <- lists:seq(1, 10)],
    Bounded = open(Pool, <<"racing-capacity">>, 1),
    Results = concurrent([fun() -> loom_effects_pg:accept(Bounded, envelope(Id)) end || Id <- [<<"a">>, <<"b">>]]),
    ?assertEqual(1, length([ok || {ok, _} <- Results])),
    ?assertEqual(1, length([full || {error, capacity_exhausted} <- Results])).

deadlines(Pool) ->
    H = open(Pool, <<"deadlines">>, 10), E = (envelope(<<"expired">>))#{deadline_unix_ms => 1},
    ?assertEqual({error, deadline_exceeded}, loom_effects_pg:accept(H, E)),
    {ok, C = #{outcome := cancelled}} = loom_effects_pg:fence(H, E),
    ?assertEqual({ok, C}, loom_effects_pg:accept(H, E)),
    ?assertEqual({ok, C}, loom_effects_pg:complete(H, E, fun(_) -> error(invoked) end)),
    Soon = (envelope(<<"expires-in-callback">>))#{deadline_unix_ms => erlang:system_time(millisecond) + 1000},
    {ok, _} = loom_effects_pg:accept(H, Soon),
    ?assertEqual({error, deadline_exceeded}, loom_effects_pg:complete(H, Soon, fun(Tx) ->
        write(Tx, <<"expired">>), timer:sleep(1100), 0 end)),
    ?assertEqual([], read(Pool, <<"expired">>)),
    ?assertMatch({ok, #{outcome := cancelled}}, loom_effects_pg:cancel(H, Soon)).

borrower_death(Pool) ->
    H = open(Pool, <<"death">>, 10), E = envelope(<<"death">>),
    {ok, A} = loom_effects_pg:accept(H, E), Parent = self(), Ref = make_ref(),
    {Pid, M} = spawn_monitor(fun() -> loom_effects_pg:complete(H, E, fun(Tx) ->
        write(Tx, <<"death">>), Parent ! {Ref, written}, receive never -> 0 end end) end),
    receive {Ref, written} -> ok after 5000 -> error(write_timeout) end,
    exit(Pid, kill), receive {'DOWN', M, process, Pid, killed} -> ok after 5000 -> error(death_timeout) end,
    ?assertEqual({ok, A}, loom_effects_pg:inspect(H, E)),
    ?assertEqual([], read(Pool, <<"death">>)).

lost_commit(Pool) ->
    Proxy = (runtime())#{port => list_to_integer(os:getenv("LOOM_PG_COMMIT_PROXY_PORT"))},
    {ok, Proxied} = loom_pg_pool:start(loom_effect_proxy_pool, Proxy),
    try
        H = open(Proxied, <<"lost-commit">>, 10), E = envelope(<<"lost-commit">>),
        {ok, _} = loom_effects_pg:accept(H, E), erlang:put(callbacks, 0),
        ?assertEqual({error, durability_unknown}, loom_effects_pg:complete(H, E, fun(Tx) ->
            erlang:put(callbacks, erlang:get(callbacks) + 1),
            write(Tx, <<"lost-commit">>), loom_effects_pg:query(Tx, "SELECT 'loom_pg2_drop_commit_reply'", []), 0 end)),
        ?assertEqual(1, erlang:erase(callbacks)),
        Direct = open(Pool, <<"lost-commit">>, 10),
        {ok, D = #{outcome := completed}} = loom_effects_pg:inspect(Direct, E),
        ?assertEqual([{1}], read(Pool, <<"lost-commit">>)),
        ?assertEqual({ok, D}, loom_effects_pg:complete(Direct, E, fun(_) -> error(replayed) end))
    after loom_pg_pool:stop(Proxied) end.

reopen(Pool) ->
    H = open(Pool, <<"atomic">>, 10), E = envelope(<<"atomic">>), {ok, D} = loom_effects_pg:inspect(H, E),
    {ok, P2} = loom_pg_pool:start(loom_effect_reopen_pool, runtime()),
    try
        H2 = open(P2, <<"atomic">>, 10),
        ?assertEqual({ok, D}, loom_effects_pg:inspect(H2, E)),
        ?assertEqual({ok, D}, loom_effects_pg:complete(H2, E, fun(_) -> error(replayed) end))
    after loom_pg_pool:stop(P2) end,
    {ok, P3} = loom_pg_pool:start(loom_effect_reopen_pool, runtime()),
    try ?assertEqual({ok, D}, loom_effects_pg:inspect(open(P3, <<"atomic">>, 10), E))
    after loom_pg_pool:stop(P3) end.

concurrent(Funs) ->
    Parent = self(), Ref = make_ref(),
    Jobs = [spawn_monitor(fun() -> receive go -> ok end, Parent ! {Ref, Fun()} end) || Fun <- Funs],
    [P ! go || {P, _} <- Jobs],
    Values = [receive {Ref, R} -> R after 10000 -> error(race_timeout) end || _ <- Jobs],
    [receive {'DOWN', M, process, P, normal} -> ok after 1000 -> error(worker_failed) end || {P, M} <- Jobs], Values.
open(Pool, NS, Limit) -> {ok, H} = loom_effects_pg:open(Pool, NS, Limit), H.
envelope(Id) -> loom_host_test_fixture:envelope(Id).
write(Tx, Key) -> {ok, 1} = loom_effects_pg:query(Tx, "INSERT INTO public.host_values(key,value) VALUES($1,1)", [Key]), ok.
read(Pool, Key) ->
    loom_pg_pool:with_connection(Pool, fun(P) ->
        {ok, _, Rows} = loom_pg_connection:query(P, "SELECT value FROM public.host_values WHERE key=$1", [Key]), Rows end).
runtime() -> config("LOOM_PG_TEST_RUNTIME_PASSWORD", <<"loom_runtime">>).
config(Var, User) -> #{host => <<"127.0.0.1">>, port => list_to_integer(os:getenv("LOOM_PG_TEST_PORT")),
    database => <<"loom_pg4_effects">>, username => User, password => list_to_binary(os:getenv(Var)), tls => local,
    pool_size => 4, statement_timeout_ms => 3000, lock_timeout_ms => 2000, transaction_timeout_ms => 15000}.

rescued(Fun) -> try Fun() catch throw:Reason -> Reason end.
