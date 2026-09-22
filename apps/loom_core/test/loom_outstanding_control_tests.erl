-module(loom_outstanding_control_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("loom_store/include/loom_store.hrl").
-export([authorize/4, vm/0]).

protocol_test() ->
    C = command(<<"change">>, 0, 0),
    [?assertMatch({ok, _}, loom_protocol:validate(set_outstanding_capacity, C#{max_outstanding => N}))
        || N <- [null, 0, 1, 1000000]],
    Bad = [C#{max_outstanding => infinity}, C#{max_outstanding => -1}, C#{max_outstanding => 1000001},
        C#{max_outstanding => 1.5}, C#{max_outstanding => <<"1">>}, C#{expected_revision => -1},
        C#{reason => <<" \n ">>}, C#{reason => <<255>>}, C#{reason => binary:copy(<<"x">>, 4097)},
        C#{scope => #{}}, C#{max_workers => 1}, C#{actor => #{}}, C#{command_id => <<>>},
        maps:remove(expected_revision, C)],
    [?assertMatch({error, _}, loom_protocol:validate(set_outstanding_capacity, B)) || B <- Bad],
    ?assertMatch({error, _}, loom_protocol:validate(outstanding_capacity_query,
        #{schema_version => 1, tenant => <<"x">>})).

receipts_test_() -> {timeout, 30, fun() -> each(fun(I, _) ->
    ?assertMatch({ok, #{revision := 0, max_outstanding := 2, admission_closed := false}}, query(I)),
    C = command(<<"close">>, 0, 0), {ok, R} = loom_control:set_outstanding_capacity(I, context(), C),
    ?assertMatch(#{revision := 1, previous_max_outstanding := 2, max_outstanding := 0}, R),
    ?assertEqual({ok, R}, result(I, context(), <<"close">>)),
    [?assertMatch({error, #{code := idempotency_conflict}}, loom_control:set_outstanding_capacity(I, context(), Other))
        || Other <- [C#{reason => <<"different">>}, C#{max_outstanding => null}, C#{expected_revision => 1}]],
    ?assertMatch({error, #{code := stale_revision}}, loom_control:set_outstanding_capacity(I, context(), C#{command_id => <<"stale">>})),
    ?assertMatch({error, #{code := not_found}}, result(I, context(), <<"stale">>)),
    {ok, _} = loom_control:set_outstanding_capacity(I, context(), command(<<"unlimited">>, 1, null)),
    ?assertEqual({ok, R}, loom_control:set_outstanding_capacity(I, context(), C)),
    ?assertMatch({ok, #{revision := 2, max_outstanding := null, admission_closed := false}}, query(I)),
    Actor = (context())#{actor => #{id => <<"different">>, authority_ref => <<"grant">>}},
    ?assertMatch({error, #{code := forbidden}}, loom_control:set_outstanding_capacity(I, Actor, C)),
    ?assertMatch({error, #{code := not_found}}, result(I, Actor, <<"close">>)),
    Scope = (context())#{scope => (maps:get(scope, context()))#{resource => <<"other">>}},
    ?assertMatch({error, #{code := not_found}}, result(I, Scope, <<"close">>)),
    ?assertMatch({ok, #{revision := 3}}, loom_control:set_outstanding_capacity(I, Scope, command(<<"close">>, 2, 1))),
    %% Independent worker revision, command namespace and admission ceiling.
    {ok, _} = loom_control:set_capacity(I, context(), #{schema_version => 1, command_id => <<"close">>,
        expected_revision => 0, max_workers => 0, reason => <<"Pause workers separately">>}),
    ?assertMatch({ok, #{max_outstanding := 1, revision := 3}}, query(I)),
    ?assertEqual({ok, R}, result(I, context(), <<"close">>)),
    ?assertEqual(nomatch, binary:match(term_to_binary(R), <<"authority_ref">>))
end) end}.

admission_serialization_test_() -> {timeout, 30, fun() -> each(fun(I, _) ->
    Options = loom_instance:options(I), Store = store(I), Parent = self(),
    %% An admission holding the setting lock commits before a waiting close.
    Admitter = spawn(fun() -> loom_store:transaction(Store, fun() ->
        A = loom_operation_capacity:admit(Store, loom_outstanding_control:limit(Options)),
        Parent ! {reservation_ready, self()}, receive commit -> ok after 3000 -> error(timeout) end,
        ok = loom_pg_test_instance:put_execution(Store, execution(<<"before-close">>, queued, A))
    end), Parent ! admission_committed end),
    receive {reservation_ready, Admitter} -> ok after 3000 -> error(timeout) end,
    spawn(fun() -> Parent ! {closed, loom_control:set_outstanding_capacity(I, context(), command(<<"close">>, 0, 0))} end),
    receive {closed, _} -> error(close_crossed_reservation_transaction) after 40 -> ok end,
    Admitter ! commit,
    receive admission_committed -> ok after 3000 -> error(timeout) end,
    receive {closed, R} -> ?assertMatch({ok, _}, R) after 3000 -> error(timeout) end,
    ?assertMatch(#{reserved := false, limit := 0}, reserve(I, <<"after-close">>)),
    {ok, Existing} = loom_store:get(Store, executions, <<"before-close">>),
    ?assertMatch(#{status := held, limit_at_admission := 2}, loom_operation_capacity:projection(Existing)),
    %% Lowering below held usage preserves reservations, including legacy uncertainty.
    ok = loom_pg_test_instance:put_execution(Store, #execution{id = <<"legacy">>, project_id = <<"legacy">>, status = uncertain}),
    {ok, _} = loom_control:set_outstanding_capacity(I, context(), command(<<"one">>, 1, 1)),
    ?assertMatch(#{reserved := false, limit := 1}, reserve(I, <<"over-limit">>)),
    ok = loom_pg_test_instance:put_execution(Store, Existing#execution{status = completed}),
    ?assertMatch(#{reserved := false}, reserve(I, <<"legacy-still-held">>)),
    {ok, Legacy} = loom_store:get(Store, executions, <<"legacy">>),
    ok = loom_pg_test_instance:put_execution(Store, Legacy#execution{status = completed}),
    [spawn(fun() -> Parent ! {admitted, reserve(I, integer_to_binary(N))} end) || N <- lists:seq(1, 8)],
    Replies = [receive {admitted, A} -> A after 3000 -> error(timeout) end || _ <- lists:seq(1, 8)],
    ?assertEqual(1, length([A || A = #{reserved := true} <- Replies]))
end) end}.

concurrent_changes_test_() -> {timeout, 30, fun() -> each(fun(I, _) ->
    Parent = self(), C = command(<<"same">>, 0, 0),
    [spawn(fun() -> Parent ! {changed, loom_control:set_outstanding_capacity(I, context(), C)} end) || _ <- lists:seq(1, 8)],
    Replies = [receive {changed, R} -> R after 3000 -> error(timeout) end || _ <- lists:seq(1, 8)],
    ?assertEqual(1, length(lists:usort(Replies))), ?assertMatch([{ok, #{revision := 1}} | _], Replies),
    [spawn(fun() -> Parent ! {changed, loom_control:set_outstanding_capacity(I, context(), command(integer_to_binary(N), 1, N))} end)
        || N <- lists:seq(1, 8)],
    Results = [receive {changed, R} -> R after 3000 -> error(timeout) end || _ <- lists:seq(1, 8)],
    ?assertEqual(1, length([R || R = {ok, _} <- Results])),
    ?assertEqual(7, length([R || R = {error, #{code := stale_revision}} <- Results]))
end) end}.

authority_and_caller_loss_test_() -> {timeout, 30, fun() -> each(fun(I, T) ->
    C = command(<<"close">>, 0, 0), M = loom_instance:service(I, loom_capacity_manager), Parent = self(),
    ok = sys:suspend(M), spawn(fun() -> Parent ! {queued, loom_control:set_outstanding_capacity(I, context(), C)} end),
    await(fun() -> case process_info(M, message_queue_len) of {message_queue_len, N} -> N > 0 end end),
    ets:insert(T, {manage_outstanding_capacity, deny}), ok = sys:resume(M),
    receive {queued, R} -> ?assertMatch({error, #{code := forbidden}}, R) after 3000 -> error(timeout) end,
    ?assertMatch({ok, #{revision := 0}}, query(I)),
    ets:insert(T, {manage_outstanding_capacity, {pause, self()}}),
    {Caller, Ref} = spawn_monitor(fun() -> loom_control:set_outstanding_capacity(I, context(), C) end),
    receive {authorizing, Manager} ->
        exit(Caller, kill), receive {'DOWN', Ref, process, Caller, killed} -> ok after 3000 -> error(timeout) end,
        ets:delete(T, manage_outstanding_capacity), Manager ! continue
    after 3000 -> error(timeout) end,
    ?assertMatch({ok, #{revision := 1, admission_closed := true}}, query(I)),
    {ok, Receipt} = result(I, context(), <<"close">>),
    ets:insert(T, {manage_outstanding_capacity, deny}),
    ?assertMatch({error, #{code := forbidden}}, loom_control:set_outstanding_capacity(I, context(), C)),
    ?assertEqual({ok, Receipt}, result(I, context(), <<"close">>)),
    ets:insert(T, {observe_capacity, deny}),
    ?assertMatch({error, #{code := forbidden}}, query(I)),
    ?assertMatch({error, #{code := forbidden}}, result(I, context(), <<"close">>))
end) end}.

authority_after_store_wait_test_() -> {timeout, 30, fun() -> each(fun(I, T) ->
    Store = store(I), Parent = self(),
    Locker = spawn(fun() -> loom_store:transaction(Store, fun() ->
        {ok, _} = loom_store:get(Store, capacity_controls, outstanding_operations),
        Parent ! setting_locked, receive unlock -> ok after 3000 -> error(timeout) end
    end), Parent ! unlocked end),
    receive setting_locked -> ok after 3000 -> error(timeout) end,
    ets:insert(T, {manage_outstanding_capacity, {pause, self()}}),
    spawn(fun() -> Parent ! {change_result, loom_control:set_outstanding_capacity(I, context(), command(<<"late-denied">>, 0, 0))} end),
    receive {authorizing, Manager} ->
        Manager ! continue,
        ets:insert(T, {manage_outstanding_capacity, deny}),
        Locker ! unlock
    after 3000 -> error(timeout) end,
    receive unlocked -> ok after 3000 -> error(timeout) end,
    receive {change_result, R} -> ?assertMatch({error, #{code := forbidden}}, R) after 3000 -> error(timeout) end,
    ?assertMatch({ok, #{revision := 0, max_outstanding := 2}}, query(I)),
    ?assertMatch({error, #{code := not_found}}, result(I, context(), <<"late-denied">>))
end) end}.

restart_and_invalid_setting_test_() -> {timeout, 30, fun() -> each(fun(I, _) ->
    C = command(<<"close">>, 0, 0), {ok, R} = loom_control:set_outstanding_capacity(I, context(), C),
    M = loom_instance:service(I, loom_capacity_manager), exit(M, kill),
    await(fun() -> try loom_instance:service(I, loom_capacity_manager) =/= M catch _:_ -> false end end),
    ?assertMatch({ok, #{revision := 1, max_outstanding := 0}}, query(I)),
    ?assertEqual({ok, R}, loom_control:set_outstanding_capacity(I, context(), C)),
    Store = store(I), {ok, S} = loom_store:get(Store, capacity_controls, outstanding_operations),
    ok = loom_store:put(Store, capacity_controls, S#capacity_control{data = #{version => 99}}),
    ?assertMatch({error, #{code := unsupported_capacity_version}}, loom_outstanding_control:initialize(#{store => Store})),
    ?assertMatch({error, #{code := unsupported_capacity_version}}, query(I)),
    Failure = try reserve(I, <<"must-not-admit">>) catch error:Why -> Why end,
    ?assert(case Failure of
        #{code := unsupported_capacity_version} -> true;
        {transaction_aborted, {#{code := unsupported_capacity_version}, _}} -> true;
        _ -> false
    end),
    ok = loom_store:put(Store, capacity_controls, S),
    ?assertMatch({error, not_found}, loom_store:get(Store, executions, <<"must-not-admit">>))
end) end}.

abrupt_restore_test_() -> {timeout, 45, fun() ->
    Dir = filename:join("/tmp", "loom-outstanding-vm-" ++ integer_to_list(erlang:system_time(nanosecond))),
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
    case Mode of "restore" -> ok = mnesia:install_fallback(filename:join(Dir, "outstanding.backup"), [{scope, local}]); _ -> ok end,
    with_instance(mnesia, case Mode of "commit" -> 2; _ -> 99 end, fun(I, _) ->
        C = command(<<"durable-close">>, 0, 0),
        case Mode of
            "commit" ->
                #{reserved := true} = reserve(I, <<"retained">>),
                {ok, R} = loom_control:set_outstanding_capacity(I, context(), C),
                ok = file:write_file(filename:join(Dir, "manifest"), term_to_binary(R));
            "reopen" ->
                {ok, Bytes} = file:read_file(filename:join(Dir, "manifest")), R = binary_to_term(Bytes),
                {ok, #{revision := 1, max_outstanding := 0}} = query(I),
                #{reserved := false} = reserve(I, <<"closed-after-restart">>),
                {ok, R} = result(I, context(), <<"durable-close">>),
                {ok, _} = loom_control:set_outstanding_capacity(I, context(), command(<<"later">>, 1, 1)),
                #{reserved := false} = reserve(I, <<"held-before-restart">>),
                {ok, R} = loom_control:set_outstanding_capacity(I, context(), C),
                {ok, #{revision := 2, max_outstanding := 1}} = query(I),
                gen_server:stop(I, shutdown, 10000),
                ok = mnesia:backup(filename:join(Dir, "outstanding.backup"));
            "restore" ->
                {ok, Bytes} = file:read_file(filename:join(Dir, "manifest")), R = binary_to_term(Bytes),
                {ok, #{revision := 2, max_outstanding := 1}} = query(I),
                {ok, R} = loom_control:set_outstanding_capacity(I, context(), C),
                #{reserved := false} = reserve(I, <<"still-held-after-restore">>),
                {ok, E} = loom_store:get(store(I), executions, <<"retained">>),
                ok = loom_store:put(store(I), executions, E#execution{status = completed}),
                #{reserved := true, limit := 1} = reserve(I, <<"released-after-restore">>),
                {ok, #{revision := 2, max_outstanding := 1}} = query(I)
        end,
        erlang:halt(0, [{flush, false}])
    end).

reserve(I, Id) ->
    Store = store(I), Options = loom_instance:options(I),
    loom_store:transaction(Store, fun() ->
        A = loom_operation_capacity:admit(Store, loom_outstanding_control:limit(Options)),
        ok = loom_pg_test_instance:put_execution(Store, execution(Id, queued, A)), A
    end).
execution(Id, Status, A) -> #execution{id = Id, project_id = Id, task_id = <<Id/binary, "-task">>, status = Status, result = #{capacity => A}}.
query(I) -> loom_query:outstanding_capacity(I, context(), #{schema_version => 1}).
result(I, C, Id) -> loom_query:outstanding_capacity_result(I, C, #{schema_version => 1, command_id => Id}).
store(I) -> loom_services:store(loom_instance:options(I)).
command(Id, Rev, N) -> #{schema_version => 1, command_id => Id, expected_revision => Rev,
    max_outstanding => N, reason => <<"Operator review">>}.
context() -> #{schema_version => 1, scope => #{application => <<"outstanding">>, tenant => <<"tenant">>, resource => <<"workspace">>},
    actor => #{id => <<"operator">>, authority_ref => <<"grant">>}}.
authorize(Action, _, Resource, #{table := T}) ->
    case Action of manage_outstanding_capacity -> #{instance_id := _, command := _} = Resource; _ -> ok end,
    case ets:lookup(T, Action) of
        [{_, deny}] -> deny;
        [{_, {pause, Owner}}] -> Owner ! {authorizing, self()}, receive continue -> allow after 3000 -> deny end;
        _ -> allow
    end.
with_instance(Storage, Fun) -> with_instance(Storage, 2, Fun).
with_instance(Storage, BootLimit, Fun) ->
    Table = ets:new(outstanding_policy, [public, set]),
    {ok, I} = loom_pg_test_instance:start_link(#{id => <<"outstanding-fixture">>, storage => Storage,
        capacity => #{max_workers => 3, max_outstanding => BootLimit},
        authorization => #{module => ?MODULE, options => #{table => Table}}}), unlink(I),
    try Fun(I, Table) after
        case is_process_alive(I) of true -> gen_server:stop(I, shutdown, 10000); false -> ok end,
        ets:delete(Table)
    end.
each(Fun) -> with_instance(ets, Fun), with_mnesia(fun() -> with_instance(mnesia, Fun) end).
with_mnesia(Fun) ->
    Old = application:get_env(mnesia, dir), Running = lists:keymember(mnesia, 1, application:which_applications()),
    application:stop(mnesia), Dir = filename:join("/tmp", "loom-outstanding-" ++ integer_to_list(erlang:system_time(nanosecond))),
    application:set_env(mnesia, dir, Dir),
    try Fun() after application:stop(mnesia),
        case Old of {ok, Value} -> application:set_env(mnesia, dir, Value); _ -> application:unset_env(mnesia, dir) end,
        case Running of true -> application:ensure_all_started(mnesia); _ -> ok end,
        file:del_dir_r(Dir)
    end.
await(Fun) -> await(Fun, 200).
await(_, 0) -> error(timeout);
await(Fun, N) -> case Fun() of true -> ok; false -> timer:sleep(10), await(Fun, N - 1) end.
