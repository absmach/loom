-module(loom_acceptance_coordinator_tests).
-include_lib("eunit/include/eunit.hrl").

%% terminate/2 releases a held capacity slot as a best-effort cleanup
%% (loom_code_capacity_manager's own owner-death monitor is the actual
%% guarantee), but that release used the default 5000ms gen_server:call
%% timeout -- an unresponsive capacity manager during shutdown stalled the
%% whole one_for_all supervision tree's termination for exactly that long.
%% Confirmed by direct reproduction before fixing: a suspended capacity
%% manager made this call take ~5001ms; bounding it makes it ~1001ms.
terminate_does_not_stall_on_unresponsive_capacity_manager_test() ->
    application:set_env(loom_code_store, backend, loom_code_store_ets),
    ok = loom_code_store:init(),
    {ok, CapPid} = loom_code_capacity_manager:start_link(#{max_workers => 1}),
    unlink(CapPid),
    sys:suspend(CapPid),
    State = #{options => #{}, busy => #{capacity_ref => make_ref()}},
    Start = erlang:monotonic_time(millisecond),
    ok = loom_acceptance_coordinator:terminate(shutdown, State),
    Elapsed = erlang:monotonic_time(millisecond) - Start,
    sys:resume(CapPid),
    ok = gen_server:stop(CapPid),
    ?assert(Elapsed < 2000).
