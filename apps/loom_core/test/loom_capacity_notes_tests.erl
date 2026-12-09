%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% The capacity manager admits every step, so it must answer even while the
%% store stalls: its history notes are written by their own process, in order.
-module(loom_capacity_notes_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("loom_store/include/loom_store.hrl").

stalled_store_does_not_hold_admission_test_() -> {timeout, 20, fun() ->
    {ok, Store} = loom_store:open(<<"capacity-notes">>, ets),
    {ok, M} = loom_capacity_manager:start_link(unregistered, #{store => Store, max_workers => 1}),
    unlink(M),
    Test = self(),
    %% A writer holding the store: every other write waits for it.
    Holder = spawn(fun() ->
        loom_store:transaction(Store, fun() -> Test ! holding, receive go -> ok end end)
    end),
    receive holding -> ok end,
    try
        {Micros, Replies} = timer:tc(fun() ->
            [loom_capacity_manager:request(M, <<"run">>, T, <<"user">>, normal, self()) || T <- [<<"a">>, <<"b">>]]
        end),
        ?assertMatch([{granted, _}, {queued, _}], Replies),
        ?assert(Micros < 1000000),
        Holder ! go,
        %% Written once the store is free, in order.
        await(fun() -> length(loom_store:list_events(Store, <<"run">>)) =:= 2 end),
        ?assertMatch([#event{type = capacity_granted, task_id = <<"a">>},
            #event{type = capacity_queued, task_id = <<"b">>}], loom_store:list_events(Store, <<"run">>))
    after
        exit(Holder, kill),
        exit(M, shutdown)
    end
end}.

await(Done) -> await(Done, 200).
await(Done, 0) -> ?assert(Done());
await(Done, N) -> case Done() of true -> ok; false -> timer:sleep(25), await(Done, N - 1) end.
