-module(loom_budget_control_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("loom_store/include/loom_store.hrl").
-export([authorize/4, vm/0]).

protocol_test() ->
    C = command(<<"change">>, 0, 0),
    [?assertMatch({ok, _}, loom_protocol:validate(set_budget, C#{budget_microunits => N}))
        || N <- [null, 0, 1, 9007199254740991]],
    Bad = [C#{budget_microunits => infinity}, C#{budget_microunits => -1}, C#{budget_microunits => 9007199254740992},
        C#{budget_microunits => 1.5}, C#{budget_microunits => <<"1">>}, C#{expected_revision => -1},
        C#{reason => <<" \n ">>}, C#{reason => <<255>>}, C#{reason => binary:copy(<<"x">>, 4097)},
        C#{scope => #{}}, C#{max_workers => 1}, C#{actor => #{}}, C#{command_id => <<>>},
        maps:remove(expected_revision, C)],
    [?assertMatch({error, _}, loom_protocol:validate(set_budget, B)) || B <- Bad],
    ?assertMatch({error, _}, loom_protocol:validate(budget_query,
        #{schema_version => 1, tenant => <<"x">>})).

receipts_test_() -> {timeout, 30, fun() -> each(fun(I, _) ->
    ?assertMatch({ok, #{revision := 0, budget_microunits := 2, enabled := true}}, query(I)),
    C = command(<<"close">>, 0, 0), {ok, R} = loom_control:set_budget(I, context(), C),
    ?assertMatch(#{revision := 1, previous_budget_microunits := 2, budget_microunits := 0}, R),
    ?assertEqual({ok, R}, result(I, context(), <<"close">>)),
    [?assertMatch({error, #{code := idempotency_conflict}}, loom_control:set_budget(I, context(), Other))
        || Other <- [C#{reason => <<"different">>}, C#{budget_microunits => null}, C#{expected_revision => 1}]],
    ?assertMatch({error, #{code := stale_revision}}, loom_control:set_budget(I, context(), C#{command_id => <<"stale">>})),
    ?assertMatch({error, #{code := not_found}}, result(I, context(), <<"stale">>)),
    {ok, _} = loom_control:set_budget(I, context(), command(<<"disable">>, 1, null)),
    ?assertEqual({ok, R}, loom_control:set_budget(I, context(), C)),
    ?assertMatch({ok, #{revision := 2, budget_microunits := null, enabled := false}}, query(I)),
    Actor = (context())#{actor => #{id => <<"different">>, authority_ref => <<"grant">>}},
    ?assertMatch({error, #{code := forbidden}}, loom_control:set_budget(I, Actor, C)),
    ?assertMatch({error, #{code := not_found}}, result(I, Actor, <<"close">>)),
    Scope = (context())#{scope => (maps:get(scope, context()))#{resource => <<"other">>}},
    ?assertMatch({error, #{code := not_found}}, result(I, Scope, <<"close">>)),
    ?assertMatch({ok, #{revision := 3}}, loom_control:set_budget(I, Scope, command(<<"close">>, 2, 1))),
    %% Independent worker revision, command namespace and admission ceiling.
    {ok, _} = loom_control:set_capacity(I, context(), #{schema_version => 1, command_id => <<"close">>,
        expected_revision => 0, max_workers => 0, reason => <<"Pause workers separately">>}),
    {ok, _} = loom_control:set_outstanding_capacity(I, context(), #{schema_version => 1, command_id => <<"close">>,
        expected_revision => 0, max_outstanding => 0, reason => <<"Close admission separately">>}),
    ?assertMatch({ok, #{budget_microunits := 1, revision := 3}}, query(I)),
    {ok, Snapshot} = query(I),
    ?assertEqual([budget_microunits, enabled, instance_id, revision, schema_version], lists:sort(maps:keys(Snapshot))),
    ?assertEqual({ok, R}, result(I, context(), <<"close">>)),
    ?assertEqual(nomatch, binary:match(term_to_binary(R), <<"authority_ref">>))
end) end}.

admission_serialization_test_() -> {timeout, 30, fun() -> each(fun(I, _) ->
    Store = store(I), Parent = self(),
    Admitter = spawn(fun() -> loom_store:transaction(Store, fun() ->
        #{reason := admitted} = reserve(I, <<"before-change">>),
        Parent ! {reservation_ready, self()}, receive commit -> ok after 3000 -> error(timeout) end
    end), Parent ! admission_committed end),
    receive {reservation_ready, Admitter} -> ok after 3000 -> error(timeout) end,
    spawn(fun() -> Parent ! {changed, loom_control:set_budget(I, context(), command(<<"lower">>, 0, 0))} end),
    receive {changed, _} -> error(change_crossed_reservation_transaction) after 40 -> ok end,
    Admitter ! commit,
    receive admission_committed -> ok after 3000 -> error(timeout) end,
    receive {changed, R} -> ?assertMatch({ok, _}, R) after 3000 -> error(timeout) end,
    ?assertMatch(#{reason := instance_budget_exhausted, limit_microunits := 0}, reserve(I, <<"after-change">>)),
    {ok, Existing} = loom_store:get(Store, executions, <<"before-change">>),
    ?assertMatch(#{status := reserved, limit_at_admission := 2}, loom_budget:projection(Existing)),
    {ok, _} = loom_control:set_budget(I, context(), command(<<"raise">>, 1, 2)),
    %% Verified charges also consume the ceiling, even when their operation slot is released.
    ok = loom_store:put(Store, executions, Existing#execution{status = completed,
        result = (Existing#execution.result)#{budget_usage => 1, budget_receipt => <<"verified">>}}),
    [spawn(fun() -> Parent ! {admitted, reserve(I, integer_to_binary(N))} end) || N <- lists:seq(1, 8)],
    Replies = [receive {admitted, A} -> A after 3000 -> error(timeout) end || _ <- lists:seq(1, 8)],
    ?assertEqual(1, length([A || A = #{reason := admitted} <- Replies])),
    ?assertEqual(7, length([A || A = #{reason := instance_budget_exhausted} <- Replies]))
end) end}.

disabled_admission_serialization_test_() -> {timeout, 30, fun() -> each(fun(I, _) ->
    {ok, _} = loom_control:set_budget(I, context(), command(<<"disable">>, 0, null)),
    Parent = self(), Store = store(I),
    Admitter = spawn(fun() -> loom_store:transaction(Store, fun() ->
        #{reason := not_configured} = reserve(I, <<"unbudgeted-before-enable">>),
        Parent ! {disabled_admission_ready, self()}, receive commit -> ok after 3000 -> error(timeout) end
    end), Parent ! disabled_admission_committed end),
    receive {disabled_admission_ready, Admitter} -> ok after 3000 -> error(timeout) end,
    spawn(fun() -> Parent ! {enabled, loom_control:set_budget(I, context(), command(<<"enable">>, 1, 100))} end),
    receive {enabled, _} -> error(enable_crossed_unbudgeted_admission) after 40 -> ok end,
    Admitter ! commit,
    receive disabled_admission_committed -> ok after 3000 -> error(timeout) end,
    receive {enabled, R} -> ?assertMatch({ok, _}, R) after 3000 -> error(timeout) end,
    ?assertMatch(#{reason := budget_history_unknown}, reserve(I, <<"after-enable">>))
end) end}.

zero_disable_and_history_test_() -> {timeout, 30, fun() -> each(fun(I, _) ->
    {ok, _} = loom_control:set_budget(I, context(), command(<<"zero">>, 0, 0)),
    ?assertMatch(#{reason := admitted}, reserve(I, <<"free">>, 0, 100)),
    ?assertMatch(#{reason := instance_budget_exhausted}, reserve(I, <<"billable">>)),
    {ok, _} = loom_control:set_budget(I, context(), command(<<"raise">>, 1, 10)),
    ?assertMatch(#{reason := workflow_budget_exhausted}, reserve(I, <<"workflow-limit">>, 1, 0)),
    ?assertMatch(#{reason := reservation_not_configured}, reserve(I, <<"missing-reserve">>, undefined, 100)),
    ?assertMatch(#{reason := admitted}, reserve(I, <<"held">>, 10, 100)),
    Before = lists:sort(loom_store:list(store(I), executions)),
    {ok, _} = loom_control:set_budget(I, context(), command(<<"disable">>, 2, null)),
    ?assertEqual(Before, lists:sort(loom_store:list(store(I), executions))),
    ?assertMatch(#{reason := not_configured}, reserve(I, <<"unaccounted">>)),
    {ok, _} = loom_control:set_budget(I, context(), command(<<"reenable">>, 3, 100)),
    ?assertMatch(#{reason := budget_history_unknown}, reserve(I, <<"unknown-history">>)),
    %% Cancelling never-dispatched work releases it; old budgeted reservations remain.
    {ok, U} = loom_store:get(store(I), executions, <<"unaccounted">>),
    ok = loom_store:put(store(I), executions, U#execution{status = cancelled}),
    {ok, _} = loom_control:set_budget(I, context(), command(<<"held-limit">>, 4, 10)),
    ?assertMatch(#{reason := instance_budget_exhausted}, reserve(I, <<"not-reset">>)),
    {ok, H} = loom_store:get(store(I), executions, <<"held">>),
    ?assertMatch(#{status := reserved, reserved_microunits := 10, limit_at_admission := 10}, loom_budget:projection(H)),
    %% Effective corrections, including overruns, remain charged after changing limits.
    ok = loom_store:put(store(I), executions, H#execution{status = completed,
        result = (H#execution.result)#{budget_usage => 5, budget_receipt => <<"original">>,
            budget_corrections => [#{usage_microunits => 15, receipt_ref => <<"fixture-correction">>}]}}),
    {ok, _} = loom_control:set_budget(I, context(), command(<<"corrected-limit">>, 5, 15)),
    ?assertMatch(#{reason := instance_budget_exhausted}, reserve(I, <<"overrun">>)),
    ?assertMatch(#{reason := admitted}, reserve(I, <<"zero-after-charges">>, 0, 100))
end) end}.

concurrent_changes_test_() -> {timeout, 30, fun() -> each(fun(I, _) ->
    Parent = self(), C = command(<<"same">>, 0, 0),
    [spawn(fun() -> Parent ! {changed, loom_control:set_budget(I, context(), C)} end) || _ <- lists:seq(1, 8)],
    Replies = [receive {changed, R} -> R after 3000 -> error(timeout) end || _ <- lists:seq(1, 8)],
    ?assertEqual(1, length(lists:usort(Replies))), ?assertMatch([{ok, #{revision := 1}} | _], Replies),
    [spawn(fun() -> Parent ! {changed, loom_control:set_budget(I, context(), command(integer_to_binary(N), 1, N))} end)
        || N <- lists:seq(1, 8)],
    Results = [receive {changed, R} -> R after 3000 -> error(timeout) end || _ <- lists:seq(1, 8)],
    ?assertEqual(1, length([R || R = {ok, _} <- Results])),
    ?assertEqual(7, length([R || R = {error, #{code := stale_revision}} <- Results]))
end) end}.

authority_and_caller_loss_test_() -> {timeout, 30, fun() -> each(fun(I, T) ->
    C = command(<<"close">>, 0, 0), M = loom_instance:service(I, loom_capacity_manager), Parent = self(),
    ok = sys:suspend(M), spawn(fun() -> Parent ! {queued, loom_control:set_budget(I, context(), C)} end),
    await(fun() -> case process_info(M, message_queue_len) of {message_queue_len, N} -> N > 0 end end),
    ets:insert(T, {manage_budget, deny}), ok = sys:resume(M),
    receive {queued, R} -> ?assertMatch({error, #{code := forbidden}}, R) after 3000 -> error(timeout) end,
    ?assertMatch({ok, #{revision := 0}}, query(I)),
    ets:insert(T, {manage_budget, {pause, self()}}),
    {Caller, Ref} = spawn_monitor(fun() -> loom_control:set_budget(I, context(), C) end),
    receive {authorizing, Manager} ->
        exit(Caller, kill), receive {'DOWN', Ref, process, Caller, killed} -> ok after 3000 -> error(timeout) end,
        ets:delete(T, manage_budget), Manager ! continue
    after 3000 -> error(timeout) end,
    ?assertMatch({ok, #{revision := 1, enabled := true}}, query(I)),
    {ok, Receipt} = result(I, context(), <<"close">>),
    ets:insert(T, {manage_budget, deny}),
    ?assertMatch({error, #{code := forbidden}}, loom_control:set_budget(I, context(), C)),
    ?assertEqual({ok, Receipt}, result(I, context(), <<"close">>)),
    ets:insert(T, {observe_budget, deny}),
    ?assertMatch({error, #{code := forbidden}}, query(I)),
    ?assertMatch({error, #{code := forbidden}}, result(I, context(), <<"close">>))
end) end}.

authority_after_store_wait_test_() -> {timeout, 30, fun() -> each(fun(I, T) ->
    Store = store(I), Parent = self(),
    Locker = spawn(fun() -> loom_store:transaction(Store, fun() ->
        {ok, _} = loom_store:get(Store, capacity_controls, operation_budget),
        Parent ! setting_locked, receive unlock -> ok after 3000 -> error(timeout) end
    end), Parent ! unlocked end),
    receive setting_locked -> ok after 3000 -> error(timeout) end,
    ets:insert(T, {manage_budget, {pause, self()}}),
    spawn(fun() -> Parent ! {change_result, loom_control:set_budget(I, context(), command(<<"late-denied">>, 0, 0))} end),
    receive {authorizing, Manager} ->
        Manager ! continue,
        ets:insert(T, {manage_budget, deny}),
        Locker ! unlock
    after 3000 -> error(timeout) end,
    receive unlocked -> ok after 3000 -> error(timeout) end,
    receive {change_result, R} -> ?assertMatch({error, #{code := forbidden}}, R) after 3000 -> error(timeout) end,
    ?assertMatch({ok, #{revision := 0, budget_microunits := 2}}, query(I)),
    ?assertMatch({error, #{code := not_found}}, result(I, context(), <<"late-denied">>))
end) end}.

restart_and_invalid_setting_test_() -> {timeout, 30, fun() -> each(fun(I, _) ->
    C = command(<<"close">>, 0, 0), {ok, R} = loom_control:set_budget(I, context(), C),
    M = loom_instance:service(I, loom_capacity_manager), exit(M, kill),
    await(fun() -> try loom_instance:service(I, loom_capacity_manager) =/= M catch _:_ -> false end end),
    ?assertMatch({ok, #{revision := 1, budget_microunits := 0}}, query(I)),
    ?assertEqual({ok, R}, loom_control:set_budget(I, context(), C)),
    Store = store(I), {ok, S} = loom_store:get(Store, capacity_controls, operation_budget),
    ok = loom_store:put(Store, capacity_controls, S#capacity_control{data = #{version => 99}}),
    ?assertMatch({error, #{code := unsupported_budget_version}}, loom_budget_control:initialize(#{store => Store})),
    ?assertMatch({error, #{code := unsupported_budget_version}}, query(I)),
    Failure = try reserve(I, <<"must-not-admit">>) catch error:Why -> Why end,
    ?assert(case Failure of
        #{code := unsupported_budget_version} -> true;
        {transaction_aborted, {#{code := unsupported_budget_version}, _}} -> true;
        _ -> false
    end),
    ok = loom_store:put(Store, capacity_controls, S),
    ?assertMatch({error, not_found}, loom_store:get(Store, executions, <<"must-not-admit">>))
end) end}.

abrupt_restore_test_() -> {timeout, 45, fun() ->
    Dir = filename:join("/tmp", "loom-budget-control-vm-" ++ integer_to_list(erlang:system_time(nanosecond))),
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
    case Mode of "restore" -> ok = mnesia:install_fallback(filename:join(Dir, "budget.backup"), [{scope, local}]); _ -> ok end,
    with_instance(mnesia, case Mode of "commit" -> 2; _ -> 99 end, fun(I, _) ->
        C = command(<<"durable-close">>, 0, 0),
        case Mode of
            "commit" ->
                #{reason := admitted} = reserve(I, <<"charged">>),
                {ok, Charged} = loom_store:get(store(I), executions, <<"charged">>),
                ok = loom_store:put(store(I), executions, Charged#execution{status = completed,
                    result = (Charged#execution.result)#{budget_usage => 1, budget_receipt => <<"verified-charge">>}}),
                #{reason := admitted} = reserve(I, <<"retained">>),
                {ok, R} = loom_control:set_budget(I, context(), C),
                ok = file:write_file(filename:join(Dir, "manifest"), term_to_binary(R));
            "reopen" ->
                {ok, Bytes} = file:read_file(filename:join(Dir, "manifest")), R = binary_to_term(Bytes),
                {ok, #{revision := 1, budget_microunits := 0}} = query(I),
                #{reason := instance_budget_exhausted} = reserve(I, <<"closed-after-restart">>),
                {ok, R} = result(I, context(), <<"durable-close">>),
                {ok, _} = loom_control:set_budget(I, context(), command(<<"later">>, 1, 2)),
                #{reason := instance_budget_exhausted} = reserve(I, <<"held-before-restart">>),
                {ok, R} = loom_control:set_budget(I, context(), C),
                {ok, #{revision := 2, budget_microunits := 2}} = query(I),
                gen_server:stop(I, shutdown, 10000),
                ok = mnesia:backup(filename:join(Dir, "budget.backup"));
            "restore" ->
                {ok, Bytes} = file:read_file(filename:join(Dir, "manifest")), R = binary_to_term(Bytes),
                {ok, #{revision := 2, budget_microunits := 2}} = query(I),
                {ok, R} = loom_control:set_budget(I, context(), C),
                #{reason := instance_budget_exhausted} = reserve(I, <<"still-held-after-restore">>),
                {ok, Charge} = loom_store:get(store(I), executions, <<"charged">>),
                #{status := settled, usage_microunits := 1} = loom_budget:projection(Charge),
                {ok, E} = loom_store:get(store(I), executions, <<"retained">>),
                ok = loom_store:put(store(I), executions, E#execution{status = completed}),
                #{reason := admitted, limit_microunits := 2} = reserve(I, <<"released-after-restore">>),
                {ok, #{revision := 2, budget_microunits := 2}} = query(I)
        end,
        erlang:halt(0, [{flush, false}])
    end).

reserve(I, Id) -> reserve(I, Id, 1, 100).
reserve(I, Id, Amount, WorkflowLimit) ->
    Store = store(I),
    loom_store:transaction(Store, fun() ->
        TaskId = <<Id/binary, "-task">>,
        Step = #{id => <<"step">>, operation => <<"fixture.draft">>, operation_version => <<"1">>},
        Definition = #{steps => [Step], limits => #{max_cost_microunits => WorkflowLimit}},
        P = #project{id = Id, planning_context = #{workflow => #{definition => Definition,
            task_ids => #{<<"step">> => TaskId}}}},
        T = #task{id = TaskId, project_id = Id},
        Options = (loom_instance:options(I))#{operations => #{{<<"fixture.draft">>, <<"1">>} => #{reserve_microunits => Amount}}},
        {Granted, Budget} = loom_budget:admit(Store, P, T, Options),
        ok = loom_pg_test_instance:put_execution(Store, #execution{id = Id, project_id = Id, task_id = TaskId,
            status = queued, result = Budget#{capacity => #{reserved => Granted}}}),
        maps:get(budget, Budget, #{reason => not_configured})
    end).
query(I) -> loom_query:budget(I, context(), #{schema_version => 1}).
result(I, C, Id) -> loom_query:budget_result(I, C, #{schema_version => 1, command_id => Id}).
store(I) -> loom_services:store(loom_instance:options(I)).
command(Id, Rev, N) -> #{schema_version => 1, command_id => Id, expected_revision => Rev,
    budget_microunits => N, reason => <<"Operator review">>}.
context() -> #{schema_version => 1, scope => #{application => <<"budget-control">>, tenant => <<"tenant">>, resource => <<"workspace">>},
    actor => #{id => <<"operator">>, authority_ref => <<"grant">>}}.
authorize(Action, _, Resource, #{table := T}) ->
    case Action of manage_budget -> #{instance_id := _, command := _} = Resource; _ -> ok end,
    case ets:lookup(T, Action) of
        [{_, deny}] -> deny;
        [{_, {pause, Owner}}] -> Owner ! {authorizing, self()}, receive continue -> allow after 3000 -> deny end;
        _ -> allow
    end.
with_instance(Storage, Fun) -> with_instance(Storage, 2, Fun).
with_instance(Storage, BootLimit, Fun) ->
    Table = ets:new(budget_policy, [public, set]),
    {ok, I} = loom_pg_test_instance:start_link(#{id => <<"budget-control-fixture">>, storage => Storage,
        capacity => #{max_workers => 3, max_outstanding => 2}, budget_microunits => BootLimit,
        authorization => #{module => ?MODULE, options => #{table => Table}}}), unlink(I),
    try Fun(I, Table) after
        case is_process_alive(I) of true -> gen_server:stop(I, shutdown, 10000); false -> ok end,
        ets:delete(Table)
    end.
each(Fun) -> with_instance(ets, Fun), with_mnesia(fun() -> with_instance(mnesia, Fun) end).
with_mnesia(Fun) ->
    Old = application:get_env(mnesia, dir), Running = lists:keymember(mnesia, 1, application:which_applications()),
    application:stop(mnesia), Dir = filename:join("/tmp", "loom-budget-control-" ++ integer_to_list(erlang:system_time(nanosecond))),
    application:set_env(mnesia, dir, Dir),
    try Fun() after application:stop(mnesia),
        case Old of {ok, Value} -> application:set_env(mnesia, dir, Value); _ -> application:unset_env(mnesia, dir) end,
        case Running of true -> application:ensure_all_started(mnesia); _ -> ok end,
        file:del_dir_r(Dir)
    end.
await(Fun) -> await(Fun, 200).
await(_, 0) -> error(timeout);
await(Fun, N) -> case Fun() of true -> ok; false -> timer:sleep(10), await(Fun, N - 1) end.
