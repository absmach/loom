%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

-module(loom_pg_native_tests).
-include_lib("eunit/include/eunit.hrl").

native_parity_test_() -> case os:getenv("LOOM_PG_NATIVE_TEST") of
    "1" -> {setup, fun setup/0, fun cleanup/1, fun(_) ->
        [{module, M} || M <- [loom_workflow_tests, loom_capacity_tests,
            loom_outstanding_control_tests, loom_budget_control_tests, loom_schedule_tests,
            loom_repair_tests, loom_measurements_tests, loom_attempt_history_tests, loom_approval_timing_tests, loom_dependency_timing_tests, loom_executor_view_tests, loom_telemetry_tests]]
    end};
    _ -> []
end.

setup() ->
    {ok, _} = application:ensure_all_started(loom_core),
    C = #{host => <<"127.0.0.1">>, port => list_to_integer(os:getenv("LOOM_PG_TEST_PORT")),
        database => <<"loom_pg3">>, username => <<"loom_runtime">>,
        password => list_to_binary(os:getenv("LOOM_PG_TEST_RUNTIME_PASSWORD")), tls => local},
    {ok, Pool} = loom_pg_pool:start(loom_pg_native_test_pool, C),
    Count = counters:new(1, [atomics]),
    persistent_term:put(loom_pg_test_instance, #{pool => Pool, count => Count}),
    {Pool, Count}.

cleanup({Pool, Count}) ->
    N = counters:get(Count, 1),
    persistent_term:erase(loom_pg_test_instance),
    loom_pg_pool:stop(Pool),
    ?assert(N > 100),
    %% Machine-readable proof that the native fixture path selected PostgreSQL.
    Path = os:getenv("LOOM_PG_NATIVE_REPORT"),
    ok = file:write_file(Path, json:encode(#{postgres_instances => N})).
