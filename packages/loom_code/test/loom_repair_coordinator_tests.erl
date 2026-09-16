-module(loom_repair_coordinator_tests).
-include_lib("eunit/include/eunit.hrl").

%% Same fix, same reasoning as loom_acceptance_coordinator_tests: stop_job/1
%% (called from terminate/2, and from finish/2 on every ordinary repair
%% completion) releases a held capacity slot as a best-effort cleanup with
%% no correctness dependency on it succeeding -- so it must not block on the
%% default 5000ms gen_server:call timeout when the capacity manager is slow
%% or unresponsive.
terminate_does_not_stall_on_unresponsive_capacity_manager_test() ->
    application:set_env(loom_code_store, backend, loom_code_store_ets),
    ok = loom_code_store:init(),
    {ok, CapPid} = loom_code_capacity_manager:start_link(#{max_workers => 1}),
    unlink(CapPid),
    sys:suspend(CapPid),
    State = #{options => #{}, busy => #{capacity_ref => make_ref()}},
    Start = erlang:monotonic_time(millisecond),
    ok = loom_repair_coordinator:terminate(shutdown, State),
    Elapsed = erlang:monotonic_time(millisecond) - Start,
    sys:resume(CapPid),
    ok = gen_server:stop(CapPid),
    ?assert(Elapsed < 2000).
