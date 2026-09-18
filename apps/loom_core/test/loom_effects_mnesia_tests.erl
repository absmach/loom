-module(loom_effects_mnesia_tests).
-include_lib("eunit/include/eunit.hrl").

atomic_completion_test_() -> {timeout, 20, fun() -> with_mnesia(fun(H) ->
    E = envelope(<<"atomic">>),
    ?assertEqual({error, not_found}, loom_effects_mnesia:inspect(H, E)),
    ?assertEqual({error, not_found}, loom_effects_mnesia:cancel(H, E)),
    ?assertEqual({error, not_found}, loom_effects_mnesia:complete(H, E, fun() -> error(invoked) end)),
    {ok, Accepted} = loom_effects_mnesia:accept(H, E),
    ?assertEqual({ok, Accepted}, loom_effects_mnesia:accept(H, E)),
    {ok, Done} = loom_effects_mnesia:complete(H, E, fun() -> write(atomic, 1), #{<<"value">> => 1} end),
    ?assertMatch(#{outcome := completed, receipt_ref := _}, Done),
    ?assertEqual([{host_values, atomic, 1}], read(atomic)),
    ?assertEqual({ok, Done}, loom_effects_mnesia:complete(H, E, fun() -> error(replayed) end)),
    ?assertEqual({ok, Done}, loom_effects_mnesia:cancel(H, E)),
    ?assertEqual({ok, Done}, loom_effects_mnesia:inspect(H, E))
end) end}.

rollback_test_() -> {timeout, 20, fun() -> with_mnesia(fun(H) ->
    E = envelope(<<"rollback">>), {ok, Pending} = loom_effects_mnesia:accept(H, E),
    ?assertEqual({error, transaction_failed}, loom_effects_mnesia:complete(H, E, fun() ->
        write(exception, 1), error(private_host_error) end)),
    ?assertEqual([], read(exception)),
    ?assertEqual({error, invalid_output}, loom_effects_mnesia:complete(H, E, fun() ->
        write(oversized, 1), binary:copy(<<"x">>, 5000) end)),
    ?assertEqual([], read(oversized)),
    ?assertEqual({error, invalid_output}, loom_effects_mnesia:complete(H, E, fun() ->
        write(invalid_json, 1), self() end)),
    ?assertEqual([], read(invalid_json)),
    ?assertEqual({ok, Pending}, loom_effects_mnesia:inspect(H, E)),
    {atomic, {error, nested_transaction}} = mnesia:transaction(fun() ->
        loom_effects_mnesia:complete(H, E, fun() -> error(invoked) end) end),
    {atomic, {error, nested_transaction}} = mnesia:transaction(fun() -> loom_effects_mnesia:open(nested, 1) end)
end) end}.

cancellation_fence_test_() -> {timeout, 20, fun() -> with_mnesia(fun(H) ->
    E = envelope(<<"cancel-first">>), {ok, _} = loom_effects_mnesia:accept(H, E),
    {ok, Cancelled} = loom_effects_mnesia:cancel(H, E),
    ?assertMatch(#{outcome := cancelled}, Cancelled),
    ?assertEqual({ok, Cancelled}, loom_effects_mnesia:complete(H, E, fun() -> write(late, 1) end)),
    ?assertEqual({ok, Cancelled}, loom_effects_mnesia:accept(H, E)),
    ?assertEqual([], read(late)),
    lists:foreach(fun(N) -> race(H, integer_to_binary(N)) end, lists:seq(1, 20))
end) end}.

race(H, Id) ->
    E = envelope(Id), {ok, _} = loom_effects_mnesia:accept(H, E), Parent = self(), Ref = make_ref(),
    Jobs = [spawn_monitor(fun() -> receive go -> ok end,
        R = case Action of
            complete -> loom_effects_mnesia:complete(H, E, fun() -> write(Id, 1), #{<<"value">> => 1} end);
            cancel -> loom_effects_mnesia:cancel(H, E)
        end, Parent ! {Ref, R}
    end) || Action <- [complete, cancel]],
    [Pid ! go || {Pid, _} <- Jobs],
    [A, B] = [receive {Ref, R} -> R after 5000 -> error(race_timeout) end || _ <- Jobs],
    ?assertEqual(A, B), {ok, Result} = A,
    Expected = case maps:get(outcome, Result) of completed -> [{host_values, Id, 1}]; cancelled -> [] end,
    ?assertEqual(Expected, read(Id)),
    [receive {'DOWN', M, process, P, normal} -> ok after 5000 -> error(job_timeout) end || {P, M} <- Jobs].

preacceptance_fence_test_() -> {timeout, 20, fun() -> with_mnesia(fun(H) ->
    E = envelope(<<"not-delivered">>),
    ?assertEqual({error, not_found}, loom_effects_mnesia:cancel(H, E)),
    {ok, C = #{outcome := cancelled}} = loom_effects_mnesia:fence(H, E),
    ?assertEqual({ok, C}, loom_effects_mnesia:fence(H, E)),
    ?assertEqual({ok, C}, loom_effects_mnesia:accept(H, E)),
    ?assertEqual({ok, C}, loom_effects_mnesia:complete(H, E, fun() -> error(late_delivery) end)),
    ?assertEqual({ok, C}, loom_effects_mnesia:inspect(H, E)),
    ?assertEqual({error, binding_conflict}, loom_effects_mnesia:fence(H, E#{generation => 2})),
    Expired = (envelope(<<"expired-fence">>))#{deadline_unix_ms => 1, max_output_bytes => 1},
    {ok, EC = #{outcome := cancelled}} = loom_effects_mnesia:fence(H, Expired),
    ?assertEqual({ok, EC}, loom_effects_mnesia:accept(H, Expired)),
    ?assertEqual({ok, EC}, loom_effects_mnesia:complete(H, Expired, fun() -> error(expired) end)),
    Done = envelope(<<"already-done">>), {ok, _} = loom_effects_mnesia:accept(H, Done),
    {ok, D} = loom_effects_mnesia:complete(H, Done, fun() -> 0 end),
    ?assertEqual({ok, D}, loom_effects_mnesia:fence(H, Done)),
    {ok, Bounded} = loom_effects_mnesia:open(fence_capacity, 1),
    {ok, _} = loom_effects_mnesia:fence(Bounded, E),
    ?assertEqual({error, capacity_exhausted}, loom_effects_mnesia:fence(Bounded, Done)),
    ?assertEqual({error, capacity_exhausted}, loom_effects_mnesia:accept(Bounded, Done)),
    ?assertEqual({error, not_found}, loom_effects_mnesia:inspect(Bounded, Done)),
    {atomic, {error, nested_transaction}} = mnesia:transaction(fun() -> loom_effects_mnesia:fence(H, E) end)
end) end}.

bindings_test_() -> {timeout, 20, fun() -> with_mnesia(fun(H) ->
    E = envelope(<<"bindings">>), {ok, _} = loom_effects_mnesia:accept(H, E),
    lists:foreach(fun(Changed) ->
        ?assertEqual({error, binding_conflict}, loom_effects_mnesia:accept(H, Changed)),
        ?assertEqual({error, binding_conflict}, loom_effects_mnesia:cancel(H, Changed)),
        ?assertEqual({error, binding_conflict}, loom_effects_mnesia:fence(H, Changed)),
        ?assertEqual({error, binding_conflict}, loom_effects_mnesia:inspect(H, Changed)),
        ?assertEqual({error, binding_conflict}, loom_effects_mnesia:complete(H, Changed, fun() -> error(invoked) end))
    end, [E#{generation => 2}, E#{attempt_id => <<"other">>}, E#{workflow_id => <<"other">>},
        E#{effect => uncertain_mutation}, E#{operation_version => <<"2">>}, E#{max_output_bytes => 8192},
        E#{input => #{}, input_digest => digest(#{})}]),
    Other = E#{scope => (maps:get(scope, E))#{tenant => <<"other">>}},
    ?assertEqual({error, not_found}, loom_effects_mnesia:inspect(H, Other)),
    ?assertMatch({ok, _}, loom_effects_mnesia:accept(H, Other)),
    ?assertEqual({error, invalid_input_digest}, loom_effects_mnesia:accept(H, E#{input => #{}})),
    ?assertEqual({error, invalid_envelope}, loom_effects_mnesia:accept(H, E#{unexpected => 1}))
end) end}.

capacity_and_schema_test_() -> {timeout, 20, fun() -> with_mnesia(fun(_) ->
    {ok, H} = loom_effects_mnesia:open(bounded_receipts, 1), E = envelope(<<"one">>),
    {ok, R} = loom_effects_mnesia:accept(H, E),
    ?assertEqual({error, capacity_exhausted}, loom_effects_mnesia:accept(H, envelope(<<"two">>))),
    ?assertEqual({ok, R}, loom_effects_mnesia:accept(H, E)),
    {ok, C} = loom_effects_mnesia:cancel(H, E),
    ?assertEqual({error, capacity_exhausted}, loom_effects_mnesia:accept(H, envelope(<<"two">>))),
    ?assertEqual({ok, C}, loom_effects_mnesia:inspect(H, E)),
    ?assertEqual({error, incompatible_table}, loom_effects_mnesia:open(bounded_receipts, 2)),
    ?assertEqual({error, incompatible_table}, loom_effects_mnesia:open(host_values, 1)),
    {atomic, ok} = mnesia:create_table(ram_receipts, [{record_name, loom_host_effect}, {attributes, [key, value]}]),
    ?assertEqual({error, incompatible_table}, loom_effects_mnesia:open(ram_receipts, 1)),
    {atomic, ok} = mnesia:transaction(fun() -> mnesia:write(bounded_receipts,
        {loom_host_effect, '$loom_host_effect_schema', #{version => 2, limit => 1, count => 1}}, write) end),
    ?assertEqual({error, incompatible_table}, loom_effects_mnesia:open(bounded_receipts, 1)),
    {ok, Racing} = loom_effects_mnesia:open(racing_receipts, 1), Parent = self(), Ref = make_ref(),
    Jobs = [spawn_monitor(fun() -> receive go -> ok end,
        Parent ! {Ref, loom_effects_mnesia:accept(Racing, envelope(Id))}
    end) || Id <- [<<"left">>, <<"right">>]],
    [Pid ! go || {Pid, _} <- Jobs],
    Results = [receive {Ref, Admission} -> Admission after 5000 -> error(admission_timeout) end || _ <- Jobs],
    ?assertEqual(1, length([ok || {ok, _} <- Results])),
    ?assertEqual(1, length([full || {error, capacity_exhausted} <- Results])),
    [receive {'DOWN', M, process, P, normal} -> ok after 5000 -> error(job_timeout) end || {P, M} <- Jobs]
end) end}.

deadline_test_() -> {timeout, 20, fun() -> with_mnesia(fun(H) ->
    Expired = (envelope(<<"expired">>))#{deadline_unix_ms => 1},
    ?assertEqual({error, deadline_exceeded}, loom_effects_mnesia:accept(H, Expired)),
    E = (envelope(<<"expiring">>))#{deadline_unix_ms => erlang:system_time(millisecond) + 100},
    {ok, _} = loom_effects_mnesia:accept(H, E),
    ?assertEqual({error, deadline_exceeded}, loom_effects_mnesia:complete(H, E, fun() ->
        write(expiring, 1), timer:sleep(120), 0 end)),
    ?assertEqual([], read(expiring)),
    ?assertMatch({ok, #{outcome := cancelled}}, loom_effects_mnesia:cancel(H, E))
end) end}.

abrupt_vm_recovery_test_() -> {timeout, 40, fun() ->
    Dir = directory(),
    try lists:foreach(fun(Mode) ->
        Port = open_port({spawn_executable, os:find_executable("erl")},
            [binary, exit_status, stderr_to_stdout, {args, ["+S", "2:2", "-noshell", "-pa",
                filename:dirname(code:which(loom_effects_mnesia)), filename:dirname(code:which(loom_effects_crash_fixture)),
                "-s", "loom_effects_crash_fixture", "run", "-extra", Dir, Mode]}]),
        ?assertEqual({0, <<>>}, child_result(Port, <<>>))
    end, ["commit", "interrupt", "verify"])
    after file:del_dir_r(Dir) end
end}.
child_result(Port, Output) -> receive
    {Port, {data, Bytes}} -> child_result(Port, <<Output/binary, Bytes/binary>>);
    {Port, {exit_status, Status}} -> {Status, Output}
after 10000 -> port_close(Port), error({vm_timeout, Output}) end.

envelope(Id) -> loom_effects_crash_fixture:envelope(Id).
digest(Input) -> {ok, D} = loom_protocol:digest(payload, #{schema_version => 1, value => Input}), D.
write(Key, Value) -> mnesia:write({host_values, Key, Value}).
read(Key) -> {atomic, Rows} = mnesia:sync_transaction(fun() -> mnesia:read(host_values, Key) end), Rows.
directory() -> filename:join("/tmp", "loom-host-effects-" ++ integer_to_list(erlang:system_time(nanosecond))).
with_mnesia(Fun) ->
    _ = application:stop(mnesia), Previous = application:get_env(mnesia, dir), Dir = directory(),
    application:set_env(mnesia, dir, Dir),
    try Fun(loom_effects_crash_fixture:start()) after
        application:stop(mnesia),
        case Previous of {ok, V} -> application:set_env(mnesia, dir, V); undefined -> application:unset_env(mnesia, dir) end,
        file:del_dir_r(Dir)
    end.
