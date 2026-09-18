-module(loom_outbox_mnesia_tests).
-include_lib("eunit/include/eunit.hrl").

lifecycle_test_() -> test(fun(H, Receiver) ->
    E = envelope(<<"lifecycle">>),
    ?assertEqual({error, not_found}, loom_outbox_mnesia:inspect(H, E)),
    ?assertEqual({error, not_found}, loom_outbox_mnesia:request_cancel(H, E)),
    {ok, Queued} = enqueue(H, E),
    ?assertMatch(#{state := pending, attempts := 0, result := undefined}, Queued),
    ?assertEqual({ok, Queued}, enqueue(H, E)),
    ?assertEqual({ok, [Queued]}, loom_outbox_mnesia:pending(H, 1)),
    ?assertEqual({error, binding_conflict}, loom_outbox_mnesia:enqueue(H, E, <<"changed">>)),
    ?assertEqual({error, binding_conflict}, enqueue(H, E#{generation => 2})),
    ?assertEqual({error, invalid_input_digest}, enqueue(H, E#{input => #{}})),
    ?assertEqual({error, unsupported_effect}, enqueue(H, E#{effect => uncertain_mutation})),
    ?assertEqual({error, not_found}, loom_outbox_mnesia:inspect(H,
        E#{scope => (maps:get(scope, E))#{tenant => <<"other">>}})),
    {ok, Done} = loom_outbox_mnesia:dispatch(H, E, callbacks(Receiver)),
    ?assertMatch(#{state := settled, attempts := 1, result := #{outcome := completed}}, Done),
    NoCall = #{authorize => fun(_, _, _) -> error(repeated) end,
        deliver => fun(_, _, _) -> error(repeated) end, verify => fun(_, _, _, _) -> error(repeated) end},
    ?assertEqual({ok, Done}, loom_outbox_mnesia:dispatch(H, E, NoCall)),
    ?assertEqual({ok, Done}, loom_outbox_mnesia:request_cancel(H, E)),
    ?assertEqual({ok, []}, loom_outbox_mnesia:pending(H, 100)),
    ?assertEqual(1, count(E))
end).

lost_acknowledgement_test_() -> test(fun(H, Receiver) ->
    E = envelope(<<"lost-ack">>), {ok, _} = enqueue(H, E),
    C = callbacks(Receiver), Deliver = maps:get(deliver, C),
    Lost = C#{deliver => fun(A, D, Original) ->
        ?assertNot(mnesia:is_transaction()), {ok, _} = Deliver(A, D, Original), {error, lost}
    end},
    {ok, Unknown} = loom_outbox_mnesia:dispatch(H, E, Lost),
    ?assertMatch(#{state := uncertain, result := undefined, last_error := delivery_failed, attempts := 1}, Unknown),
    ?assertEqual(1, count(E)),
    {ok, Done} = loom_outbox_mnesia:dispatch(H, E, C),
    ?assertMatch(#{state := settled, attempts := 2, result := #{output := #{<<"writes">> := 1}}}, Done),
    ?assertEqual(1, count(E))
end).

cancellation_race_test_() -> test(fun(H, Receiver) ->
    [cancellation_race(H, Receiver, Order) || Order <- [fence_first, completion_first]]
end).

cancellation_race(H, Receiver, Order) ->
    E = envelope(atom_to_binary(Order)), {ok, _} = enqueue(H, E),
    Parent = self(), Ref = make_ref(), C = callbacks(Receiver), Deliver = maps:get(deliver, C),
    Blocked = C#{deliver => fun(A, D, Original) ->
        case Order of completion_first -> Deliver(A, D, Original); fence_first -> ok end,
        Parent ! {Ref, waiting, self()}, receive release -> ok end,
        Deliver(A, D, Original)
    end},
    {Caller, Monitor} = spawn_monitor(fun() -> Parent ! {Ref, loom_outbox_mnesia:dispatch(H, E, Blocked)} end),
    Worker = receive {Ref, waiting, P} -> P after 2000 -> error(delivery_not_started) end,
    ?assertEqual({error, busy}, loom_outbox_mnesia:dispatch(H, E, C)),
    {ok, Intent} = loom_outbox_mnesia:request_cancel(H, E),
    ?assertMatch(#{intent := fence, state := uncertain, fence_attempts := 0}, Intent),
    ?assertEqual({ok, Intent}, loom_outbox_mnesia:request_cancel(H, E)),
    {ok, Final} = loom_outbox_mnesia:dispatch(H, E, C),
    Worker ! release,
    receive {Ref, R} -> ?assertEqual({error, stale_delivery}, R) after 2000 -> error(stale_result_timeout) end,
    receive {'DOWN', Monitor, process, Caller, normal} -> ok after 2000 -> error(caller_timeout) end,
    ?assertEqual({ok, Final}, loom_outbox_mnesia:inspect(H, E)),
    case Order of
        fence_first -> ?assertMatch(#{result := #{outcome := cancelled}}, Final), ?assertEqual(0, count(E));
        completion_first -> ?assertMatch(#{result := #{outcome := completed}}, Final), ?assertEqual(1, count(E))
    end.

authorization_and_evidence_test_() -> test(fun(H, Receiver) ->
    C = callbacks(Receiver), E = envelope(<<"denied">>), {ok, _} = enqueue(H, E),
    {ok, #{state := uncertain, last_error := forbidden}} = loom_outbox_mnesia:dispatch(H, E,
        C#{authorize => fun(_, _, _) -> denied end, deliver => fun(_, _, _) -> error(must_not_deliver) end}),
    ?assertEqual(0, count(E)),
    %% Current authority is rechecked after verification, not cached from enqueue.
    Gate = atomics:new(1, []),
    {ok, #{state := uncertain, result := undefined, last_error := forbidden}} = loom_outbox_mnesia:dispatch(H, E,
        C#{authorize => fun(_, _, _) -> case atomics:add_get(Gate, 1, 1) of 1 -> ok; _ -> denied end end}),
    ?assertEqual(1, count(E)),
    {ok, #{state := settled}} = loom_outbox_mnesia:dispatch(H, E, C),
    Bad = envelope(<<"forged">>), {ok, _} = enqueue(H, Bad),
    {ok, #{state := uncertain, last_error := unverified_result}} = loom_outbox_mnesia:dispatch(H, Bad,
        C#{verify => fun(_, _, _, _) -> false end}),
    {ok, #{state := uncertain, last_error := invalid_result}} = loom_outbox_mnesia:dispatch(H, Bad,
        C#{deliver => fun(_, _, _) -> loom_effects_mnesia:inspect(Receiver, E) end}),
    {ok, #{state := uncertain, last_error := callback_failed}} = loom_outbox_mnesia:dispatch(H, Bad,
        C#{verify => fun(_, _, _, _) -> error(private_detail) end}),
    Cleanup = envelope(<<"cleanup-authority">>), {ok, _} = enqueue(H, Cleanup),
    CleanupOnly = C#{authorize => fun(fence, _, _) -> ok; (_, _, _) -> denied end},
    {ok, #{last_error := forbidden}} = loom_outbox_mnesia:dispatch(H, Cleanup, CleanupOnly),
    {ok, _} = loom_outbox_mnesia:request_cancel(H, Cleanup),
    {ok, #{state := settled, result := #{outcome := cancelled}}} = loom_outbox_mnesia:dispatch(H, Cleanup, CleanupOnly),
    ?assertEqual(0, count(Cleanup))
end).

limits_and_deadlines_test_() -> test(fun(_, Receiver) ->
    Config = #{limit => 1, max_attempts => 1, retry_delay_ms => 0, timeout_ms => 100},
    {ok, H} = loom_outbox_mnesia:open(bounded_outbox, Config),
    E = envelope(<<"bounded">>), {ok, _} = enqueue(H, E),
    ?assertEqual({error, capacity_exhausted}, enqueue(H, envelope(<<"full">>))),
    C = callbacks(Receiver),
    {ok, #{last_error := callback_timeout, attempts := 1}} = loom_outbox_mnesia:dispatch(H, E,
        C#{deliver => fun(_, _, _) -> receive never -> ok end end}),
    ?assertEqual({error, attempts_exhausted}, loom_outbox_mnesia:dispatch(H, E, C)),
    ?assertEqual({ok, []}, loom_outbox_mnesia:pending(H, 10)),
    {ok, _} = loom_outbox_mnesia:request_cancel(H, E),
    {ok, #{state := settled, fence_attempts := 1, result := #{outcome := cancelled}}} =
        loom_outbox_mnesia:dispatch(H, E, C),
    ?assertEqual({error, capacity_exhausted}, enqueue(H, envelope(<<"still-full">>))),
    ?assertEqual({error, incompatible_table}, loom_outbox_mnesia:open(bounded_outbox, Config#{limit => 2})),
    {ok, DeadlineH} = loom_outbox_mnesia:open(deadline_outbox, #{retry_delay_ms => 0}),
    Expired = (envelope(<<"expired">>))#{deadline_unix_ms => 1},
    ?assertEqual({error, deadline_exceeded}, enqueue(DeadlineH, Expired)),
    Expiring = (envelope(<<"expiring">>))#{deadline_unix_ms => erlang:system_time(millisecond) + 100},
    {ok, _} = enqueue(DeadlineH, Expiring), timer:sleep(110),
    InspectOnly = C#{deliver => fun(inspect, _, Original) -> loom_effects_mnesia:inspect(Receiver, Original) end},
    {ok, #{state := uncertain, last_error := delivery_failed}} = loom_outbox_mnesia:dispatch(DeadlineH, Expiring, InspectOnly),
    ?assertEqual(0, count(Expiring)),
    {ok, _} = loom_outbox_mnesia:request_cancel(DeadlineH, Expiring),
    {ok, #{result := #{outcome := cancelled}}} = loom_outbox_mnesia:dispatch(DeadlineH, Expiring, C)
end).

running_and_backoff_test_() -> test(fun(_, Receiver) ->
    {ok, H} = loom_outbox_mnesia:open(backoff_outbox, #{retry_delay_ms => 50}),
    E = envelope(<<"running">>), {ok, _} = enqueue(H, E), C = callbacks(Receiver),
    {ok, #{state := uncertain, result := #{outcome := running}}} = loom_outbox_mnesia:dispatch(H, E,
        C#{deliver => fun(deliver, _, Original) -> loom_effects_mnesia:accept(Receiver, Original) end}),
    ?assertEqual({error, not_due}, loom_outbox_mnesia:dispatch(H, E, C)),
    ?assertEqual({ok, []}, loom_outbox_mnesia:pending(H, 1)),
    {ok, Completed} = execute(Receiver, E), timer:sleep(60),
    {ok, [_]} = loom_outbox_mnesia:pending(H, 1),
    {ok, #{state := settled, result := Completed}} = loom_outbox_mnesia:dispatch(H, E,
        C#{deliver => fun(inspect, _, Original) -> loom_effects_mnesia:inspect(Receiver, Original) end})
end).

dispatcher_death_test_() -> test(fun(H, Receiver) ->
    E = envelope(<<"dispatcher-died">>), {ok, _} = enqueue(H, E),
    Parent = self(), Ref = make_ref(), C = callbacks(Receiver),
    {Caller, Monitor} = spawn_monitor(fun() -> loom_outbox_mnesia:dispatch(H, E,
        C#{deliver => fun(_, _, Original) ->
            {ok, _} = execute(Receiver, Original), Parent ! {Ref, self()}, receive never -> ok end
        end}) end),
    Worker = receive {Ref, P} -> P after 2000 -> error(not_started) end,
    WorkerMonitor = monitor(process, Worker), exit(Caller, kill),
    receive {'DOWN', Monitor, process, Caller, killed} -> ok after 2000 -> error(caller_alive) end,
    receive {'DOWN', WorkerMonitor, process, Worker, killed} -> ok after 2000 -> error(worker_alive) end,
    ?assertMatch({ok, #{state := uncertain, attempts := 1, result := undefined}}, loom_outbox_mnesia:inspect(H, E)),
    ?assertEqual({error, busy}, loom_outbox_mnesia:dispatch(H, E, C)),
    timer:sleep(2100),
    {ok, #{state := settled, attempts := 2}} = loom_outbox_mnesia:dispatch(H, E, C),
    ?assertEqual(1, count(E))
end).

invalid_options_test_() -> test(fun(H, _) ->
    [ ?assertEqual({error, invalid_options}, loom_outbox_mnesia:open(invalid_outbox, C)) ||
        C <- [#{limit => 0}, #{unknown => 1}, #{max_attempts => 33}, #{timeout_ms => 0}, #{retry_delay_ms => -1}]],
    ?assertEqual({error, incompatible_table}, loom_outbox_mnesia:open(host_values, #{})),
    E = envelope(<<"invalid">>),
    ?assertEqual({error, invalid_callbacks}, loom_outbox_mnesia:dispatch(H, E, #{})),
    ?assertEqual({error, invalid_destination}, loom_outbox_mnesia:enqueue(H, E, <<255>>)),
    ?assertEqual({error, invalid_options}, loom_outbox_mnesia:pending(H, 101)),
    Input = #{<<"large">> => binary:copy(<<"x">>, 65536)},
    {ok, Digest} = loom_protocol:digest(payload, #{schema_version => 1, value => Input}),
    ?assertEqual({error, envelope_too_large}, enqueue(H, E#{input => Input, input_digest => Digest})),
    {atomic, {error, nested_transaction}} = mnesia:transaction(fun() -> enqueue(H, E) end),
    {atomic, {error, nested_transaction}} = mnesia:transaction(fun() -> loom_outbox_mnesia:open(nested_outbox, #{}) end)
end).

concurrent_admission_and_schema_test_() -> test(fun(_, _) ->
    {ok, H} = loom_outbox_mnesia:open(admission_outbox, #{limit => 1}),
    Parent = self(), Ref = make_ref(),
    Jobs = [spawn_monitor(fun() -> receive go -> ok end, Parent ! {Ref, enqueue(H, envelope(Id))} end)
        || Id <- [<<"left">>, <<"right">>]],
    [P ! go || {P, _} <- Jobs],
    Results = [receive {Ref, R} -> R after 2000 -> error(admission_timeout) end || _ <- Jobs],
    ?assertEqual(1, length([R || {ok, R} <- Results])),
    ?assertEqual(1, length([full || {error, capacity_exhausted} <- Results])),
    [receive {'DOWN', M, process, P, normal} -> ok after 2000 -> error(caller_timeout) end || {P, M} <- Jobs],
    {ok, [Row]} = loom_outbox_mnesia:pending(H, 1), E = maps:get(envelope, Row),
    Key = maps:with([instance_id, scope, operation_id], E),
    {atomic, ok} = mnesia:transaction(fun() ->
        [{loom_host_delivery, Key, Stored}] = mnesia:read(admission_outbox, Key, write),
        mnesia:write(admission_outbox, {loom_host_delivery, Key, Stored#{state => settled}}, write)
    end),
    ?assertEqual({error, incompatible_record}, loom_outbox_mnesia:inspect(H, E)),
    ?assertEqual({error, incompatible_record}, loom_outbox_mnesia:pending(H, 1)),
    {atomic, ok} = mnesia:transaction(fun() ->
        mnesia:write(admission_outbox, {loom_host_delivery, '$loom_host_outbox_schema',
            #{version => 2, config => #{}, count => 1}}, write)
    end),
    ?assertEqual({error, incompatible_table}, loom_outbox_mnesia:open(admission_outbox, #{limit => 1}))
end).

callbacks(Receiver) -> #{authorize => fun(_, _, _) -> ok end,
    deliver => fun
        (deliver, _, E) -> execute(Receiver, E);
        (inspect, _, E) -> loom_effects_mnesia:inspect(Receiver, E);
        (fence, _, E) -> loom_effects_mnesia:fence(Receiver, E)
    end,
    verify => fun(_, _, E, R) -> loom_effects_mnesia:inspect(Receiver, E) =:= {ok, R} end}.

execute(Receiver, E) ->
    case loom_effects_mnesia:accept(Receiver, E) of
        {ok, #{outcome := running}} -> loom_effects_mnesia:complete(Receiver, E, fun() ->
            N = count_in_transaction(E) + 1, mnesia:write({host_values, maps:get(operation_id, E), N}), #{<<"writes">> => N}
        end);
        Result -> Result
    end.

count(E) -> {atomic, N} = mnesia:sync_transaction(fun() -> count_in_transaction(E) end), N.
count_in_transaction(E) -> case mnesia:read(host_values, maps:get(operation_id, E), write) of
    [] -> 0; [{host_values, _, N}] -> N
end.
envelope(Id) -> loom_effects_crash_fixture:envelope(Id).
enqueue(H, E) -> loom_outbox_mnesia:enqueue(H, E, <<"receiver">>).
test(Fun) -> {timeout, 20, fun() ->
    _ = application:stop(mnesia), Previous = application:get_env(mnesia, dir),
    Dir = filename:join("/tmp", "loom-outbox-" ++ integer_to_list(erlang:system_time(nanosecond))),
    application:set_env(mnesia, dir, Dir),
    try
        Receiver = loom_effects_crash_fixture:start(),
        {ok, H} = loom_outbox_mnesia:open(host_outbox, #{retry_delay_ms => 0, timeout_ms => 1000}),
        Fun(H, Receiver)
    after
        application:stop(mnesia),
        case Previous of {ok, V} -> application:set_env(mnesia, dir, V); undefined -> application:unset_env(mnesia, dir) end,
        file:del_dir_r(Dir)
    end
end}.
