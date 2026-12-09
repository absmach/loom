%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

-module(loom_executor_view_tests).
-include_lib("eunit/include/eunit.hrl").
-export([snapshot/2, authorize/4]).

projection_test() -> with_instance(fun(I, Table) ->
    Now = erlang:system_time(millisecond), C = context(), Scope = maps:get(scope, C),
    Rows = [(row(<<"fresh">>, Now))#{active => 0, max_concurrency => 8},
        row(<<"stale">>, Now - 60000), maps:remove(observed_at_unix_ms, row(<<"missing">>, Now)),
        row(<<"future">>, Now + 60000), (row(<<"foreign">>, Now))#{scope => Scope#{tenant => <<"other">>}},
        row(<<"hidden">>, Now)],
    set(Table, Now, Rows), ets:insert(Table, {{deny, <<"hidden">>}, true}),
    {ok, View} = query(I), ?assertEqual(available, maps:get(status, View)),
    [Fresh, Future, Missing, Stale] = maps:get(executors, View),
    ?assertMatch(#{executor_id := <<"fresh">>, connectivity := connected, eligible_operations := [#{name := <<"op">>}], health := healthy, freshness := fresh, active := 0, max_concurrency := 8}, Fresh),
    ?assertMatch(#{health := unknown, freshness := clock_skew, max_concurrency := null}, Future),
    ?assertMatch(#{health := unknown, freshness := unknown, observed_at_unix_ms := null}, Missing),
    ?assertMatch(#{health := unknown, reported_health := healthy, connectivity := unknown, eligible_operations := null, capabilities := null, freshness := stale, active := null}, Stale),
    ?assertEqual(nomatch, binary:match(term_to_binary(View), <<"private-provider-secret">>)),
    set(Table, Now - 60000, [row(<<"recent-row-in-old-snapshot">>, Now)]),
    ?assertMatch({ok, #{freshness := stale, executors := [#{health := unknown, freshness := stale}]}}, query(I)),
    set(Table, Now, []), ?assertMatch({ok, #{status := available, freshness := fresh, executors := []}}, query(I)),
    ets:insert(Table, {observe_executors, deny}),
    ets:insert(Table, {mode, must_not_call}),
    ?assertMatch({error, #{code := forbidden}}, query(I)),
    receive unexpected_provider_call -> error(unauthorized_callback) after 0 -> ok end
end).

invalid_snapshots_test() -> with_instance(fun(I, Table) ->
    Now = erlang:system_time(millisecond), R = row(<<"one">>, Now),
    set(Table, Now, [R#{executor_id => integer_to_binary(N)} || N <- lists:seq(1, 128)]),
    {ok, Full} = query(I), ?assertEqual(128, length(maps:get(executors, Full))),
    LargeScope = maps:map(fun(_, _) -> binary:copy(<<"s">>, 256) end, maps:get(scope, R)),
    Large = [(R#{executor_id => integer_to_binary(N), name => binary:copy(<<"n">>, 256), scope => LargeScope}) || N <- lists:seq(1, 128)],
    Cases = [[R, R], [R#{secret => <<"private-provider-secret">>}], [R#{health => green}],
        [R#{observed_at_unix_ms => -1}], [R#{active => 1.5}],
        [R#{executor_id => integer_to_binary(N)} || N <- lists:seq(1, 129)], Large],
    [?assertMatch({ok, #{status := invalid_response, executors := []}}, begin set(Table, Now, Rows), query(I) end) || Rows <- Cases],
    ets:insert(Table, {reply, {ok, #{schema_version => 9, observed_at_unix_ms => Now, executors => []}}}),
    ?assertMatch({ok, #{status := invalid_response}}, query(I))
end).

callback_failure_test_() -> {timeout, 5, fun() -> with_instance(fun(I, Table) ->
    ets:insert(Table, {mode, crash}), ?assertMatch({ok, #{status := unavailable}}, query(I)),
    ets:insert(Table, {mode, hang}),
    {Micros, Result} = timer:tc(fun() -> query(I) end),
    ?assertMatch({ok, #{status := unavailable, executors := []}}, Result),
    ?assert(Micros < 1000000),
    Pid = receive {provider_worker, Worker} -> Worker after 1000 -> error(no_worker) end,
    wait_dead(Pid),
    ?assert(is_process_alive(I)),
    ets:insert(Table, {mode, normal}), set(Table, erlang:system_time(millisecond), []),
    ?assertMatch({ok, #{status := available}}, query(I))
end) end}.

caller_exit_test_() -> {timeout, 5, fun() -> with_instance(fun(I, Table) ->
    ets:insert(Table, {mode, hang}),
    Reader = spawn(fun() -> query(I) end),
    Worker = receive {provider_worker, P} -> P after 1000 -> error(no_worker) end,
    exit(Reader, kill), wait_dead(Worker), ?assert(is_process_alive(I))
end) end}.

revocation_during_callback_test_() -> {timeout, 5, fun() -> with_instance(fun(I, Table) ->
    ets:insert(Table, {mode, pause}), Parent = self(),
    spawn(fun() -> Parent ! {query_reply, query(I)} end),
    Worker = receive {provider_worker, P} -> P after 1000 -> error(no_worker) end,
    ets:insert(Table, {observe_executors, deny}), Worker ! continue,
    receive {query_reply, R} -> ?assertMatch({error, #{code := forbidden}}, R) after 1000 -> error(no_reply) end
end) end}.

instance_boundaries_test() ->
    {ok, I} = loom_pg_test_instance:start_link(#{id => <<"inventory-off">>, storage => ets,
        authorization => #{module => ?MODULE, options => #{}}}), unlink(I),
    try
        ?assertMatch({ok, #{status := not_configured}}, query(I)),
        ?assertMatch({error, #{code := invalid_input}}, loom_query:executors(I, context(), #{schema_version => 1, secret => true})),
        ?assertMatch({error, #{code := invalid_input}}, loom_query:executors(I, #{}, #{schema_version => 1}))
    after gen_server:stop(I) end,
    [?assertEqual({error, invalid_instance_options}, loom_instance:start_link(#{id => <<"bad-inventory">>,
        executor_inventory => #{module => ?MODULE, options => #{}, stale_after_ms => Age}})) || Age <- [0, 99, 300001, infinity]].

query(I) -> loom_query:executors(I, context(), #{schema_version => 1}).
context() -> #{schema_version => 1, scope => #{application => <<"fixture">>, tenant => <<"tenant">>, resource => <<"executors">>},
    actor => #{id => <<"operator">>, authority_ref => <<"grant">>}}.
row(Id, At) -> #{executor_id => Id, name => Id, scope => maps:get(scope, context()), health => healthy, observed_at_unix_ms => At, connectivity => connected,
    eligible_operations => [#{name => <<"op">>, version => <<"1">>}], capabilities => [<<"host-declared">>]}.
set(Table, At, Rows) -> ets:insert(Table, {reply, {ok, #{schema_version => 1, observed_at_unix_ms => At, executors => Rows}}}).
with_instance(Fun) ->
    Table = ets:new(inventory_fixture, [public, set]), set(Table, erlang:system_time(millisecond), []),
    {ok, I} = loom_pg_test_instance:start_link(#{id => <<"inventory-fixture">>, storage => ets,
        executor_inventory => #{module => ?MODULE, options => #{table => Table, owner => self(), secret => <<"private-provider-secret">>}},
        authorization => #{module => ?MODULE, options => #{table => Table}}}), unlink(I),
    try Fun(I, Table) after gen_server:stop(I), ets:delete(Table) end.
authorize(_, _, _, Options) when map_size(Options) =:= 0 -> allow;
authorize(Action, _, Resource, #{table := T}) ->
    case {ets:lookup(T, Action), maps:get(executor_id, Resource, undefined)} of
        {[{_, deny}], _} -> deny;
        {_, undefined} -> allow;
        {_, Id} -> case ets:lookup(T, {deny, Id}) of [] -> allow; _ -> deny end
    end.
snapshot(_, #{table := T, owner := Owner}) ->
    case ets:lookup(T, mode) of
        [{_, must_not_call}] -> Owner ! unexpected_provider_call, error(denied_callback);
        [{_, crash}] -> error(private_failure);
        [{_, hang}] -> Owner ! {provider_worker, self()}, receive never -> ok end;
        [{_, pause}] -> Owner ! {provider_worker, self()}, receive continue -> ok end;
        _ -> ok
    end,
    [{reply, R}] = ets:lookup(T, reply), R.
wait_dead(Pid) -> Ref = monitor(process, Pid), receive {'DOWN', Ref, process, Pid, _} -> ok after 1000 -> error(worker_leaked) end.
