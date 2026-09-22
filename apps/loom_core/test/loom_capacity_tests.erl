-module(loom_capacity_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("loom_store/include/loom_store.hrl").
-export([authorize/4, vm/0]).

protocol_test() ->
    C = command(<<"change">>, 0, 0),
    [?assertMatch({ok, _}, loom_protocol:validate(set_capacity, C#{max_workers => N})) || N <- [0, 1, 1024]],
    Bad = [C#{max_workers => -1}, C#{max_workers => 1025}, C#{max_workers => 1.5},
        C#{expected_revision => -1}, C#{reason => <<" \n ">>}, C#{reason => binary:copy(<<"x">>, 4097)},
        C#{reason => <<255>>}, C#{scope => #{}}, C#{max_outstanding => 1}, C#{actor => #{}},
        C#{command_id => <<>>}, maps:remove(expected_revision, C)],
    [?assertMatch({error, _}, loom_protocol:validate(set_capacity, B)) || B <- Bad],
    ?assertMatch({error, _}, loom_protocol:validate(capacity_query, #{schema_version => 1, tenant => <<"x">>})).

receipts_test_() -> {timeout, 30, fun() -> each(fun(I, _) ->
    ?assertMatch({ok, #{revision := 0, max_workers := 3, paused := false}}, query(I)),
    C = command(<<"pause">>, 0, 0), {ok, R} = loom_control:set_capacity(I, context(), C),
    ?assertMatch(#{revision := 1, previous_max_workers := 3, max_workers := 0, reason := <<"Operator review">>}, R),
    ?assertMatch({ok, #{revision := 1, paused := true}}, query(I)),
    ?assertEqual({ok, R}, result(I, context(), <<"pause">>)),
    [?assertMatch({error, #{code := idempotency_conflict}}, loom_control:set_capacity(I, context(), Other))
        || Other <- [C#{reason => <<"other">>}, C#{max_workers => 2}, C#{expected_revision => 1}]],
    ?assertMatch({error, #{code := stale_revision}}, loom_control:set_capacity(I, context(), C#{command_id => <<"stale">>})),
    ?assertMatch({error, #{code := not_found}}, result(I, context(), <<"stale">>)),
    {ok, _} = loom_control:set_capacity(I, context(), command(<<"resume">>, 1, 2)),
    ?assertEqual({ok, R}, loom_control:set_capacity(I, context(), C)),
    ?assertMatch({ok, #{revision := 2, max_workers := 2}}, query(I)),
    Actor = (context())#{actor => #{id => <<"different">>, authority_ref => <<"grant">>}},
    ?assertMatch({error, #{code := forbidden}}, loom_control:set_capacity(I, Actor, C)),
    ?assertMatch({error, #{code := not_found}}, result(I, Actor, <<"pause">>)),
    Scope = (context())#{scope => (maps:get(scope, context()))#{resource => <<"other">>}},
    ?assertMatch({error, #{code := not_found}}, result(I, Scope, <<"pause">>)),
    ?assertMatch({error, #{code := stale_revision}}, loom_control:set_capacity(I, Scope, C)),
    ?assertMatch({ok, #{revision := 3}}, loom_control:set_capacity(I, Scope, C#{expected_revision => 2})),
    M = loom_instance:service(I, loom_capacity_manager),
    ?assertEqual({error, use_control_api}, loom_capacity_manager:set_limit(M, 5)),
    ?assertMatch({ok, #{max_workers := 0}}, query(I)),
    ?assertEqual(nomatch, binary:match(term_to_binary(R), <<"authority_ref">>))
end) end}.

shrink_pause_and_owner_death_test_() -> {timeout, 30, fun() -> each(fun(I, _) ->
    M = loom_instance:service(I, loom_capacity_manager),
    Owner = spawn(fun() -> receive stop -> ok end end),
    {granted, A} = request(I, <<"a">>, self()),
    {granted, _} = request(I, <<"b">>, Owner),
    {granted, C} = request(I, <<"c">>, self()),
    {queued, D} = request(I, <<"d">>, self()),
    {queued, E} = request(I, <<"e">>, self()),
    {ok, _} = loom_control:set_capacity(I, context(), command(<<"shrink">>, 0, 1)),
    ok = loom_capacity_manager:release(M, A, 5000),
    ?assertMatch(#{queued := 2}, loom_capacity_manager:status(M)),
    ?assertEqual(2, map_size(maps:get(active, loom_capacity_manager:status(M)))),
    exit(Owner, kill), await(fun() -> map_size(maps:get(active, loom_capacity_manager:status(M))) =:= 1 end),
    receive {capacity_granted, Ref0, _} when Ref0 =:= D; Ref0 =:= E -> error(granted_above_limit) after 30 -> ok end,
    ok = loom_capacity_manager:release(M, C, 5000),
    receive {capacity_granted, D, _} -> ok after 1000 -> error(not_drained) end,
    Pause = command(<<"pause">>, 1, 0), {ok, PR} = loom_control:set_capacity(I, context(), Pause),
    ok = loom_capacity_manager:release(M, D, 5000),
    ?assertMatch(#{queued := 1, active := #{}}, loom_capacity_manager:status(M)),
    ?assertEqual(0, map_size(maps:get(active, loom_capacity_manager:status(M)))),
    receive {capacity_granted, E, _} -> error(granted_while_paused) after 30 -> ok end,
    {ok, _} = loom_control:set_capacity(I, context(), command(<<"resume">>, 2, 2)),
    receive {capacity_granted, E, _} -> ok after 1000 -> error(not_resumed) end,
    ?assertEqual({ok, PR}, loom_control:set_capacity(I, context(), Pause)),
    ?assertMatch({ok, #{max_workers := 2, paused := false}}, query(I)),
    ok = loom_capacity_manager:release(M, E, 5000)
end) end}.

concurrent_test_() -> {timeout, 30, fun() -> each(fun(I, _) ->
    Parent = self(), C = command(<<"duplicate">>, 0, 0),
    [spawn(fun() -> Parent ! {changed, loom_control:set_capacity(I, context(), C)} end) || _ <- lists:seq(1, 8)],
    Replies = [receive {changed, R} -> R after 3000 -> error(timeout) end || _ <- lists:seq(1, 8)],
    ?assertEqual(1, length(lists:usort(Replies))), ?assertMatch([{ok, #{revision := 1}} | _], Replies),
    [spawn(fun() -> Parent ! {changed, loom_control:set_capacity(I, context(), command(integer_to_binary(N), 1, N))} end)
        || N <- lists:seq(1, 8)],
    Results = [receive {changed, R} -> R after 3000 -> error(timeout) end || _ <- lists:seq(1, 8)],
    ?assertEqual(1, length([R || R = {ok, _} <- Results])),
    ?assertEqual(7, length([R || R = {error, #{code := stale_revision}} <- Results])),
    ?assertEqual(5, length(loom_store:list(store(I), capacity_controls)))
end) end}.

authority_test_() -> {timeout, 30, fun() -> each(fun(I, Table) ->
    C = command(<<"denied">>, 0, 0),
    ets:insert(Table, {manage_capacity, deny}),
    ?assertMatch({error, #{code := forbidden}}, loom_control:set_capacity(I, context(), C)),
    ?assertMatch({error, #{code := not_found}}, result(I, context(), <<"denied">>)),
    ets:delete(Table, manage_capacity), M = loom_instance:service(I, loom_capacity_manager),
    ok = sys:suspend(M), Parent = self(),
    spawn(fun() -> Parent ! {queued_command, loom_control:set_capacity(I, context(), C)} end),
    await(fun() -> case process_info(M, message_queue_len) of {message_queue_len, N} -> N > 0 end end),
    ets:insert(Table, {manage_capacity, deny}), ok = sys:resume(M),
    receive {queued_command, R} -> ?assertMatch({error, #{code := forbidden}}, R) after 3000 -> error(timeout) end,
    ets:delete(Table, manage_capacity), {ok, _} = loom_control:set_capacity(I, context(), C),
    ets:insert(Table, {manage_capacity, deny}),
    ?assertMatch({error, #{code := forbidden}}, loom_control:set_capacity(I, context(), C)),
    ?assertMatch({ok, _}, result(I, context(), <<"denied">>)),
    ets:insert(Table, {observe_capacity, deny}),
    ?assertMatch({error, #{code := forbidden}}, query(I)),
    ?assertMatch({error, #{code := forbidden}}, result(I, context(), <<"denied">>)),
    ?assertEqual(4, length(loom_store:list(store(I), capacity_controls)))
end) end}.

caller_loss_test_() -> {timeout, 30, fun() -> each(fun(I, T) ->
    C = command(<<"lost-reply">>, 0, 0),
    ets:insert(T, {manage_capacity, {pause, self()}}),
    {Caller, Ref} = spawn_monitor(fun() -> loom_control:set_capacity(I, context(), C) end),
    receive {capacity_authorizing, Manager} ->
        exit(Caller, kill),
        receive {'DOWN', Ref, process, Caller, killed} -> ok after 3000 -> error(caller_alive) end,
        ets:delete(T, manage_capacity), Manager ! continue_capacity
    after 3000 -> error(authority_timeout) end,
    {ok, #{revision := 1, max_workers := 0}} = query(I),
    {ok, R} = result(I, context(), <<"lost-reply">>),
    ?assertEqual({ok, R}, loom_control:set_capacity(I, context(), C)),
    ?assertEqual(4, length(loom_store:list(store(I), capacity_controls)))
end) end}.

restart_and_version_test_() -> {timeout, 30, fun() -> each(fun(I, _) ->
    C = command(<<"survive-service">>, 0, 0), {ok, R} = loom_control:set_capacity(I, context(), C),
    M = loom_instance:service(I, loom_capacity_manager), exit(M, kill),
    await(fun() -> try loom_instance:service(I, loom_capacity_manager) =/= M catch _:_ -> false end end),
    ?assertMatch({ok, #{revision := 1, max_workers := 0}}, query(I)),
    ?assertEqual({ok, R}, loom_control:set_capacity(I, context(), C)),
    Store = store(I), {ok, S} = loom_store:get(Store, capacity_controls, local_workers),
    ok = loom_store:put(Store, capacity_controls, S#capacity_control{data = #{version => 99}}),
    Options = #{store => Store, max_workers => 99},
    ?assertMatch({error, #{code := unsupported_capacity_version}}, loom_capacity_control:initialize(Options)),
    ok = loom_store:put(Store, capacity_controls, S)
end) end}.

abrupt_restore_test_() -> {timeout, 45, fun() ->
    Dir = filename:join("/tmp", "loom-capacity-vm-" ++ integer_to_list(erlang:system_time(nanosecond))),
    try lists:foreach(fun(Mode) ->
        Port = open_port({spawn_executable, os:find_executable("erl")}, [binary, exit_status, stderr_to_stdout,
            {args, ["+S", "2:2", "-noshell", "-pa", filename:dirname(code:which(loom_store)),
                filename:dirname(code:which(loom_control)), filename:dirname(code:which(?MODULE)),
                "-s", atom_to_list(?MODULE), "vm", "-extra", Dir, Mode]}]),
        ?assertMatch({0, _}, loom_effects_remote_tests:child_result(Port, <<>>))
    end, ["commit", "reopen", "restore"])
    after file:del_dir_r(Dir) end
end}.

vm() ->
    [Dir, Mode] = init:get_plain_arguments(),
    application:set_env(mnesia, dir, filename:join(Dir, case Mode of "restore" -> "restored"; _ -> "mnesia" end)),
    ok = filelib:ensure_dir(filename:join(Dir, "manifest")),
    case Mode of "restore" -> ok = mnesia:install_fallback(filename:join(Dir, "capacity.backup"), [{scope, local}]); _ -> ok end,
    BootLimit = case Mode of "commit" -> 3; _ -> 17 end,
    with_instance(mnesia, BootLimit, fun(I, _) ->
        C = command(<<"durable-pause">>, 0, 0),
        case Mode of
            "commit" ->
                {ok, R} = loom_control:set_capacity(I, context(), C),
                ok = file:write_file(filename:join(Dir, "manifest"), term_to_binary(R));
            "reopen" ->
                {ok, Bytes} = file:read_file(filename:join(Dir, "manifest")), R = binary_to_term(Bytes),
                {ok, #{revision := 1, max_workers := 0}} = query(I),
                {ok, R} = result(I, context(), <<"durable-pause">>),
                {ok, R} = loom_control:set_capacity(I, context(), C),
                {ok, _} = loom_control:set_capacity(I, context(), command(<<"later">>, 1, 1)),
                {ok, R} = loom_control:set_capacity(I, context(), C),
                {ok, #{revision := 2, max_workers := 1}} = query(I),
                gen_server:stop(I, shutdown, 10000),
                ok = mnesia:backup(filename:join(Dir, "capacity.backup"));
            "restore" ->
                {ok, Bytes} = file:read_file(filename:join(Dir, "manifest")), R = binary_to_term(Bytes),
                {ok, #{revision := 2, max_workers := 1}} = query(I),
                {ok, R} = result(I, context(), <<"durable-pause">>),
                {ok, R} = loom_control:set_capacity(I, context(), C),
                {ok, #{revision := 2, max_workers := 1}} = query(I)
        end,
        erlang:halt(0, [{flush, false}])
    end).

request(I, Id, Owner) ->
    Store = loom_services:store(loom_instance:options(I)),
    ok = loom_store:put(Store, projects, #project{id = Id, status = completed}),
    ok = loom_store:put(Store, tasks, #task{id = Id, project_id = Id}),
    loom_capacity_manager:request(loom_instance:service(I, loom_capacity_manager), Id, Id, <<"fixture-requester">>, normal, Owner).
query(I) -> loom_query:capacity(I, context(), #{schema_version => 1}).
result(I, C, Id) -> loom_query:capacity_result(I, C, #{schema_version => 1, command_id => Id}).
store(I) -> loom_services:store(loom_instance:options(I)).
command(Id, Rev, N) -> #{schema_version => 1, command_id => Id, expected_revision => Rev, max_workers => N, reason => <<"Operator review">>}.
context() -> #{schema_version => 1, scope => #{application => <<"capacity">>, tenant => <<"tenant">>, resource => <<"workspace">>},
    actor => #{id => <<"operator">>, authority_ref => <<"grant">>}}.
authorize(Action, _, Resource, #{table := T}) ->
    case Action of manage_capacity -> #{instance_id := _, command := _} = Resource; _ -> ok end,
    case ets:lookup(T, Action) of
        [{_, deny}] -> deny;
        [{_, {pause, Owner}}] -> Owner ! {capacity_authorizing, self()},
            receive continue_capacity -> allow after 3000 -> deny end;
        _ -> allow
    end.
with_instance(Storage, Fun) -> with_instance(Storage, 3, Fun).
with_instance(Storage, BootLimit, Fun) ->
    Table = ets:new(capacity_policy, [public, set]),
    {ok, I} = loom_pg_test_instance:start_link(#{id => <<"capacity-fixture">>, storage => Storage,
        capacity => #{max_workers => BootLimit}, authorization => #{module => ?MODULE, options => #{table => Table}}}),
    unlink(I),
    try Fun(I, Table) after
        case is_process_alive(I) of true -> gen_server:stop(I, shutdown, 10000); false -> ok end,
        ets:delete(Table)
    end.
each(Fun) -> with_instance(ets, Fun), with_mnesia(fun() -> with_instance(mnesia, Fun) end).
with_mnesia(Fun) ->
    Old = application:get_env(mnesia, dir), Running = lists:keymember(mnesia, 1, application:which_applications()),
    application:stop(mnesia), Dir = filename:join("/tmp", "loom-capacity-" ++ integer_to_list(erlang:system_time(nanosecond))),
    application:set_env(mnesia, dir, Dir),
    try Fun() after application:stop(mnesia),
        case Old of {ok, Value} -> application:set_env(mnesia, dir, Value); _ -> application:unset_env(mnesia, dir) end,
        case Running of true -> application:ensure_all_started(mnesia); _ -> ok end,
        file:del_dir_r(Dir)
    end.
await(Fun) -> await(Fun, 200).
await(_, 0) -> error(timeout);
await(Fun, N) -> case Fun() of true -> ok; false -> timer:sleep(10), await(Fun, N - 1) end.
