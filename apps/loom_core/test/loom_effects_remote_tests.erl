-module(loom_effects_remote_tests).
-export([with_receiver/2, child_result/2]).
-include_lib("eunit/include/eunit.hrl").

remote_delivery_test_() -> {timeout, 45, fun() ->
    Dir = filename:join("/tmp", "loom-remote-effects-" ++ integer_to_list(erlang:system_time(nanosecond))),
    try
        Receipts = with_receiver(Dir, fun(Port) ->
            Lost = envelope(<<"request-lost">>),
            ?assertEqual({transport_error, closed}, request(Port, {drop_request, Lost})),
            ?assertEqual({error, not_found}, request(Port, {inspect, Lost})),
            ?assertEqual({transport_error, closed}, request(Port, {drop_fence_reply, Lost})),
            {ok, Fence = #{outcome := cancelled}} = request(Port, {inspect, Lost}),
            ?assertEqual({ok, Fence}, request(Port, {execute, Lost})),
            ?assertEqual(0, request(Port, {count, Lost})),

            Done = envelope(<<"reply-lost">>),
            ?assertEqual({transport_error, closed}, request(Port, {drop_reply, Done})),
            {ok, Receipt = #{outcome := completed, output := #{<<"writes">> := 1}}} =
                request(Port, {inspect, Done}),
            ?assertEqual({ok, Receipt}, request(Port, {execute, Done})),
            ?assertEqual({ok, Receipt}, request(Port, {fence, Done})),
            ?assertEqual(1, request(Port, {count, Done})),

            %% Sender dies while an accepted worker survives in the receiver VM.
            Sender = child(["sender", integer_to_list(Port)]),
            ?assertEqual({0, <<>>}, child_result(Sender, <<>>)),
            Orphan = envelope(<<"sender-died">>),
            ?assertMatch({ok, #{outcome := running}}, request(Port, {inspect, Orphan})),
            {ok, Completed} = request(Port, {release, Orphan}),
            ?assertEqual({ok, Completed}, request(Port, {inspect, Orphan})),
            ?assertMatch(#{outcome := completed, output := #{<<"writes">> := 1}}, Completed),

            Late = envelope(<<"late-worker">>),
            {ok, #{outcome := running}} = request(Port, {start, Late}),
            {ok, Cancelled} = request(Port, {fence, Late}),
            ?assertEqual({ok, Cancelled}, request(Port, {release, Late})),
            ?assertEqual({ok, Cancelled}, request(Port, {finish, Late})),
            ?assertEqual({ok, Cancelled}, request(Port, {execute, Late})),
            ?assertEqual(0, request(Port, {count, Late})),

            %% Contending delivery and pre-acceptance fencing share the receiver lock.
            [race(Port, envelope(integer_to_binary(N))) || N <- lists:seq(1, 20)],
            Duplicate = envelope(<<"duplicate">>),
            [D | Others] = concurrent(Port, Duplicate, [execute, execute, execute, execute]),
            [?assertEqual(D, R) || R <- Others],
            {ok, DuplicateReceipt} = D,
            ?assertEqual(1, request(Port, {count, Duplicate})),
            {ok, #{outcome := running}} = request(Port, {start, envelope(<<"receiver-died">>)}),
            [{Lost, Fence, 0}, {Done, Receipt, 1}, {Orphan, Completed, 1},
                {Late, Cancelled, 0}, {Duplicate, DuplicateReceipt, 1}]
        end),
        %% Abrupt receiver shutdown; restart the same database with no sender state.
        with_receiver(Dir, fun(Port) ->
            lists:foreach(fun({E, R, Count}) ->
                ?assertEqual({ok, R}, request(Port, {inspect, E})),
                ?assertEqual({ok, R}, request(Port, {execute, E})),
                ?assertEqual({ok, R}, request(Port, {fence, E})),
                ?assertEqual(Count, request(Port, {count, E})),
                ?assertEqual({error, binding_conflict}, request(Port, {execute, E#{generation => 2}})),
                ?assertEqual({error, binding_conflict}, request(Port, {fence, E#{attempt_id => <<"changed">>}}))
            end, Receipts),
            Pending = envelope(<<"receiver-died">>),
            %% A durable admission is not proof that a worker survived receiver loss.
            ?assertMatch({ok, #{outcome := running}}, request(Port, {inspect, Pending})),
            ?assertEqual(0, request(Port, {count, Pending})),
            {ok, C = #{outcome := cancelled}} = request(Port, {fence, Pending}),
            ?assertEqual({ok, C}, request(Port, {finish, Pending})),
            ?assertEqual(0, request(Port, {count, Pending}))
        end)
    after file:del_dir_r(Dir) end
end}.

race(Port, E) ->
    [A, B] = concurrent(Port, E, [execute, fence]),
    ?assertEqual(A, B), {ok, Result} = A,
    Expected = case maps:get(outcome, Result) of completed -> 1; cancelled -> 0 end,
    ?assertEqual(Expected, request(Port, {count, E})).

concurrent(Port, E, Actions) ->
    Parent = self(), Ref = make_ref(),
    Jobs = [spawn_monitor(fun() -> receive go -> ok end,
        Parent ! {Ref, request(Port, {Action, E})}
    end) || Action <- Actions],
    [P ! go || {P, _} <- Jobs],
    Results = [receive {Ref, R} -> R after 5000 -> error(race_timeout) end || _ <- Jobs],
    [receive {'DOWN', M, process, P, normal} -> ok after 5000 -> error(worker_timeout) end || {P, M} <- Jobs],
    Results.

with_receiver(Dir, Fun) ->
    Child = child(["receiver", Dir]),
    Port = ready(Child, <<>>),
    try Fun(Port) after
        request(Port, halt),
        ?assertEqual({0, <<>>}, child_result(Child, <<>>))
    end.

child(Args) -> open_port({spawn_executable, os:find_executable("erl")},
    [binary, exit_status, stderr_to_stdout, {args, ["+S", "2:2", "-noshell", "-pa",
        filename:dirname(code:which(loom_effects_mnesia)),
        filename:dirname(code:which(loom_effects_remote_fixture)),
        "-s", "loom_effects_remote_fixture", "run", "-extra" | Args]}]).

ready(Child, Output) -> receive
    {Child, {data, Bytes}} ->
        All = <<Output/binary, Bytes/binary>>,
        case re:run(All, <<"^READY ([0-9]+)\\n$">>, [{capture, [1], binary}]) of
            {match, [Port]} -> binary_to_integer(Port);
            nomatch -> ready(Child, All)
        end;
    {Child, {exit_status, Status}} -> error({receiver_start_failed, Status, Output})
after 10000 -> port_close(Child), error({receiver_start_timeout, Output}) end.

child_result(Child, Output) -> receive
    {Child, {data, Bytes}} -> child_result(Child, <<Output/binary, Bytes/binary>>);
    {Child, {exit_status, Status}} -> {Status, Output}
after 10000 -> port_close(Child), error({child_timeout, Output}) end.

envelope(Id) -> loom_effects_crash_fixture:envelope(Id).
request(Port, Request) -> loom_effects_remote_fixture:request(Port, Request).
