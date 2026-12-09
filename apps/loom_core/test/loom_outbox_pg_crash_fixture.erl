%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Each mode runs in a fresh VM against independently persisted sender/receiver DBs.
-module(loom_outbox_pg_crash_fixture).
-export([run/0]).
run() ->
    [Mode] = init:get_plain_arguments(),
    {ok, _} = application:ensure_all_started(loom_core),
    {ok, Sender} = loom_pg_pool:start(loom_vm_sender, loom_outbox_pg_tests:runtime(<<"loom_pg4_sender">>)),
    {ok, ReceiverPool} = loom_pg_pool:start(loom_vm_receiver, loom_outbox_pg_tests:runtime(<<"loom_pg4_receiver">>)),
    put(receiver_pool, ReceiverPool),
    {ok, H} = loom_outbox_pg:open(Sender, <<"vm-outbox">>, #{limit => 3, max_attempts => 2,
        retry_delay_ms => 0, timeout_ms => 1000}),
    {ok, Receiver} = loom_effects_pg:open_receiver(ReceiverPool, <<"vm-outbox">>, 3),
    E = loom_outbox_pg_tests:envelope(<<"vm-lost">>),
    Stop = loom_outbox_pg_tests:envelope(<<"vm-fenced">>),
    Exhausted = loom_outbox_pg_tests:envelope(<<"vm-exhausted">>),
    {ok, ReceiverId} = loom_effects_pg:receiver_identity(Receiver),
    C0 = loom_outbox_pg_tests:callbacks(Receiver),
    C = C0#{authorize => fun(_, Destination, _) when Destination =:= ReceiverId -> ok end},
    case Mode of
        "queue" ->
            [{ok, _} = loom_outbox_pg:enqueue(H, Original, ReceiverId) || Original <- [E, Stop, Exhausted]],
            {ok, _} = loom_outbox_pg:request_cancel(H, Stop),
            Denied = C#{authorize => fun(_, _, _) -> denied end},
            {ok, #{attempts := 1}} = loom_outbox_pg:dispatch(H, Exhausted, Denied),
            {ok, #{attempts := 2}} = loom_outbox_pg:dispatch(H, Exhausted, Denied);
        "crash" ->
            Deliver = maps:get(deliver, C),
            loom_outbox_pg:dispatch(H, E, C#{deliver => fun(A, D, Original) ->
                {ok, #{outcome := completed}} = Deliver(A, D, Original),
                %% Receiver committed, sender has not retained the acknowledgement.
                erlang:halt(0, [{flush, false}])
            end}), error(vm_did_not_halt);
        "recover" ->
            {ok, #{state := uncertain, attempts := 1, claim_expires_unix_ms := Until}} = loom_outbox_pg:inspect(H, E),
            timer:sleep(max(0, Until - erlang:system_time(millisecond) + 20)),
            {ok, #{state := settled, attempts := 2, result := #{output := #{<<"writes">> := 1}}}} = loom_outbox_pg:dispatch(H, E, C),
            {ok, #{state := settled, fence_attempts := 1, result := #{outcome := cancelled}}} = loom_outbox_pg:dispatch(H, Stop, C),
            1 = loom_outbox_pg_tests:count(E), 0 = loom_outbox_pg_tests:count(Stop);
        "verify" ->
            {ok, #{destination := ReceiverId}} = loom_outbox_pg:inspect(H, E),
            {ok, #{state := settled, attempts := 2}} = loom_outbox_pg:dispatch(H, E, C),
            {ok, #{state := settled, fence_attempts := 1}} = loom_outbox_pg:dispatch(H, Stop, C),
            {error, attempts_exhausted} = loom_outbox_pg:dispatch(H, Exhausted, C),
            {error, capacity_exhausted} = loom_outbox_pg:enqueue(H, loom_outbox_pg_tests:envelope(<<"vm-full">>), ReceiverId),
            {ok, []} = loom_outbox_pg:pending(H, 100),
            1 = loom_outbox_pg_tests:count(E), 0 = loom_outbox_pg_tests:count(Stop)
    end,
    erlang:halt(0, [{flush, false}]).
