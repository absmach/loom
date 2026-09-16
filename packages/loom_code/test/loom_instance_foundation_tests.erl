-module(loom_instance_foundation_tests).

-include_lib("eunit/include/eunit.hrl").
-include("loom_code_store.hrl").

scoped_foundation_test_() ->
    {timeout, 30, fun() -> with_store(fun exercise_instances/0) end}.

exercise_instances() ->
    ?assertEqual({error, invalid_instance_id}, loom_code_store:open(<<>>)),
    ?assertEqual({error, invalid_instance_id}, loom_code_store:open(<<255>>)),
    ?assertEqual({error, invalid_instance_id}, loom_code_store:open(instance)),
    %% The host has already started Mnesia and owns a separate table.
    {atomic, ok} = mnesia:create_table(host_owned, [{disc_copies, [node()]},
        {attributes, [key, value]}]),
    ok = mnesia:dirty_write({host_owned, keep, unchanged}),
    Backend = application:get_env(loom_code_store, backend),
    {ok, A} = loom_code_store:open(<<"clara">>),
    PA = #project{id = <<"same">>, requested_by = <<"a">>},
    PB = PA#project{requested_by = <<"b">>},
    ok = loom_code_store:put(A, projects, PA),
    {ok, B} = loom_code_store:open(<<"synth">>),
    ?assertEqual({error, not_found}, loom_code_store:get(B, projects, <<"same">>)),
    ok = loom_code_store:put(B, projects, PB),
    {ok, A} = loom_code_store:open(<<"clara">>),
    ?assertEqual(Backend, application:get_env(loom_code_store, backend)),
    ?assertEqual([PA], loom_code_store:list(A, projects)),
    ?assertEqual([PB], loom_code_store:list(B, projects)),
    ?assertEqual([PA], loom_code_store:list_by(A, projects, fun(P) -> P#project.requested_by =:= <<"a">> end)),
    ?assertError({invalid_record, projects}, loom_code_store:put(A, projects, #task{id = <<"bad">>})),
    ?assertError({unknown_table, unknown}, loom_code_store:list(A, unknown)),
    ok = loom_code_store:delete(A, projects, <<"same">>),
    ?assertEqual({error, not_found}, loom_code_store:get(A, projects, <<"same">>)),
    ?assertEqual({ok, PB}, loom_code_store:get(B, projects, <<"same">>)),
    ok = loom_code_store:put(A, projects, PA),
    %% Existing standalone records use their original tables and survive opens.
    ok = loom_code_store_mnesia:init(),
    Legacy = PA#project{requested_by = <<"legacy">>},
    ok = loom_code_store_mnesia:put(projects, Legacy),
    {ok, A} = loom_code_store:open(<<"clara">>),
    ?assertEqual({ok, Legacy}, loom_code_store_mnesia:get(projects, <<"same">>)),
    ?assertEqual({ok, PA}, loom_code_store:get(A, projects, <<"same">>)),
    ?assertEqual(1, loom_code_store:next_event_id(A)),
    ?assertEqual(1, loom_code_store:next_event_id(B)),
    E1 = #event{id = loom_code_store:next_event_id(A), project_id = <<"same">>, type = first},
    E2 = E1#event{id = loom_code_store:next_event_id(A), type = second},
    EB = E1#event{type = other_instance},
    ok = loom_code_store:append_event(A, E2),
    ok = loom_code_store:append_event(A, E1),
    ok = loom_code_store:append_event(B, EB),
    ?assertEqual([E1, E2], loom_code_store:list_events(A, <<"same">>)),
    ?assertEqual([EB], loom_code_store:list_events(B, <<"same">>)),
    exercise_capacity(A, B),
    Before = loom_code_store:next_event_id(A),
    %% This proves orderly Mnesia application restart, not power-loss recovery.
    ok = application:stop(mnesia),
    {ok, A} = loom_code_store:open(<<"clara">>),
    {ok, B} = loom_code_store:open(<<"synth">>),
    ?assertEqual({ok, PA}, loom_code_store:get(A, projects, <<"same">>)),
    ?assertEqual({ok, PB}, loom_code_store:get(B, projects, <<"same">>)),
    ?assert(loom_code_store:next_event_id(A) > Before),
    ?assertEqual([E1, E2], [E || E <- loom_code_store:list_events(A, <<"same">>),
        E#event.type =:= first orelse E#event.type =:= second]),
    with_manager(A, fun(M) -> ?assertEqual(10, maps:get(<<"same">>, maps:get(costs, loom_code_capacity_manager:status(M)))) end),
    with_manager(B, fun(M) -> ?assertEqual(#{}, maps:get(costs, loom_code_capacity_manager:status(M))) end),
    ok = mnesia:wait_for_tables([host_owned], 10000),
    ?assertEqual([{host_owned, keep, unchanged}], mnesia:dirty_read(host_owned, keep)).

exercise_capacity(A, B) ->
    with_manager(A, fun(MA) -> with_manager(B, fun(MB) ->
        {granted, RA} = request(MA),
        {queued, QA} = request(MA),
        {granted, RB} = request(MB),
        ?assertEqual({error, not_found}, loom_code_capacity_manager:release(MB, RA, 1000)),
        ?assertEqual({error, not_found}, loom_code_capacity_manager:cancel(MB, QA, 1000)),
        #{active := ActiveA, queued := 1} = loom_code_capacity_manager:status(MA),
        ?assert(maps:is_key(RA, ActiveA)),
        ok = loom_code_capacity_manager:cancel(MA, QA, 1000),
        ok = loom_code_capacity_manager:report_cost(MA, <<"same">>, 10),
        ?assertEqual({denied, budget_exhausted}, request(MA)),
        ok = loom_code_capacity_manager:release(MB, RB, 1000),
        {granted, RB2} = request(MB),
        ok = loom_code_capacity_manager:release(MB, RB2, 1000),
        ?assertEqual(#{}, maps:get(costs, loom_code_capacity_manager:status(MB))),
        ?assertEqual([], loom_code_store:list(B, cost_ledger)),
        ?assertEqual(1, length(loom_code_store:list(A, cost_ledger)))
    end) end),
    with_manager(A, fun(M) -> ?assertEqual({denied, budget_exhausted}, request(M)) end),
    with_manager(B, fun(M) -> ?assertMatch({granted, _}, request(M)) end).

incompatible_schema_test_() ->
    {timeout, 30, fun() -> with_store(fun() ->
        {atomic, ok} = mnesia:create_table(loom_scoped_records,
            [{disc_copies, [node()]}, {attributes, [key, wrong]}]),
        ?assertMatch({error, {scoped_store_initialization,
            {error, {incompatible_table, loom_scoped_records}}}}, loom_code_store:open(<<"a">>))
    end) end}.

request(Manager) ->
    loom_code_capacity_manager:request(Manager, <<"same">>, <<"same-task">>, <<"operator">>, normal, self()).

with_manager(Store, Fun) ->
    {ok, Pid} = loom_code_capacity_manager:start_link(unregistered,
        #{store => Store, max_workers => 1, global_budget => 10}),
    try Fun(Pid) after gen_server:stop(Pid) end.

with_store(Fun) ->
    OldDir = application:get_env(mnesia, dir),
    WasRunning = lists:keymember(mnesia, 1, application:which_applications()),
    _ = application:stop(mnesia),
    Dir = filename:join("/tmp", "loom-scoped-" ++ os:getpid() ++ "-" ++
        integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_dir(filename:join(Dir, ".keep")),
    ok = application:set_env(mnesia, dir, Dir),
    try
        ok = mnesia:create_schema([node()]),
        {ok, _} = application:ensure_all_started(mnesia),
        Fun()
    after
        application:stop(mnesia),
        case OldDir of
            {ok, Value} -> application:set_env(mnesia, dir, Value);
            undefined -> application:unset_env(mnesia, dir)
        end,
        case WasRunning of true -> application:ensure_all_started(mnesia); false -> ok end,
        file:del_dir_r(Dir)
    end.
