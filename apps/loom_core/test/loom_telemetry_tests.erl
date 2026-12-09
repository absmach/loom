%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

-module(loom_telemetry_tests).
-include_lib("eunit/include/eunit.hrl").
-export([authorize/4]).

native_facades_test() -> with_instance(true, fun(I, _) ->
    C = context(), Q = #{schema_version => 1}, W = Q#{workflow_id => <<"private-workflow">>},
    A = W#{step_id => <<"private-step">>, attempt_id => <<"private-attempt">>},
    Queries = [{get, W}, {attempt, A}, {activity, A#{after_sequence => 0, limit => 1}},
        {spans, A#{after_sequence => 0, limit => 1}},
        {child_runs, A#{after_sequence => 0, limit => 1}},
        {events, W#{after_sequence => 0, limit => 1}}, {list, Q#{after_id => <<>>, limit => 1}},
        {aggregate, Q#{created_from_unix_ms => 0, created_before_unix_ms => 1000}},
        {history, Q#{from_unix_ms => 0, before_unix_ms => 1000, bucket_ms => 1000}}, {executors, Q}],
    [apply(loom_query, Operation, [I, C, Query]) || {Operation, Query} <- Queries],
    Base = W#{command_id => <<"private-command">>, expected_revision => 1},
    Attempt = Base#{step_id => <<"private-step">>, attempt_id => <<"private-attempt">>},
    {ok, [D]} = file:consult("test/fixtures/embedded_workflow.term"),
    Controls = [{submit, Q#{command_id => <<"private-command">>, host_run_id => <<"private-run">>,
        definition => D, input => #{<<"secret">> => <<"private-payload">>}}},
        {decide_gate, Base#{gate_id => <<"private-gate">>, candidate_digest => binary:copy(<<"a">>, 64),
            evidence_digest => binary:copy(<<"b">>, 64), policy_version => <<"1">>, decision => approve,
            receipt_ref => <<"private-receipt">>}},
        {cancel, Base#{reason => <<"private-reason">>}}, {resume, Base}, {retry, Attempt},
        {reconcile, Attempt}, {cancel_effect, Attempt},
        {schedule_retry, Attempt#{not_before_unix_ms => erlang:system_time(millisecond) + 1000}},
        {cancel_retry, Base#{schedule_command_id => <<"private-schedule">>}},
        {correct_usage, Attempt#{expected_usage_microunits => 1, usage_microunits => 2,
            reason => <<"private-reason">>, receipt_ref => <<"private-receipt">>}}],
    [?assertMatch({error, _}, apply(loom_control, Operation, [I, C, Command])) || {Operation, Command} <- Controls],
    {ok, View} = query(I), Rows = maps:get(series, View),
    ?assertEqual(20, length(Rows)),
    [?assertEqual(1, maps:get(count, Row)) || Row <- Rows],
    [valid_row(Row) || Row <- Rows],
    {ok, Again} = query(I), ?assertEqual(Rows, maps:get(series, Again)),
    ?assertEqual(nomatch, binary:match(iolist_to_binary(json:encode(View)), <<"private-">>)),
    %% A returned OK envelope can still carry an unavailable optional projection.
    ?assertMatch(#{ok_count := 1}, find(executors, Rows)),
    ?assertMatch(#{error_count := 1}, find(get, Rows))
end).

authority_and_boundary_test() -> with_instance(true, fun(I, Policy) ->
    ets:insert(Policy, {observe_telemetry, deny}),
    ?assertMatch({error, #{code := forbidden}}, query(I)),
    ?assertMatch({ok, _}, loom_query:list(I, context(), #{schema_version => 1, after_id => <<>>, limit => 1})),
    ets:insert(Policy, {observe_telemetry, allow}), ets:insert(Policy, {list, deny}),
    ?assertMatch({error, #{code := forbidden}}, loom_query:list(I, context(), #{schema_version => 1, after_id => <<>>, limit => 1})),
    ?assertMatch({error, #{code := invalid_input}}, loom_query:list(I, context(), #{})),
    ?assertMatch({error, #{code := invalid_input}}, loom_query:telemetry(I, context(), #{schema_version => 1, scope => #{}})),
    ?assertMatch({error, #{code := invalid_input}}, loom_query:telemetry(I, #{}, #{schema_version => 1})),
    {ok, #{series := Rows}} = query(I),
    ?assertMatch(#{count := 2, ok_count := 1, error_count := 1}, find(list, Rows)),
    %% This explicit permission covers the whole instance, not the caller's scope.
    Other = (context())#{scope => #{application => <<"other">>, tenant => <<"other">>, resource => <<"other">>}},
    {ok, #{series := Rows}} = loom_query:telemetry(I, Other, #{schema_version => 1}),
    ets:insert(Policy, {observe_telemetry, revoke_after_check}),
    ?assertMatch({error, #{code := forbidden}}, query(I))
end).

exceptions_and_missing_table_test() ->
    State = loom_telemetry:new(true), Options = #{telemetry => State},
    try
        Value = {ok, #{private => <<"never stored">>}},
        ?assertEqual(Value, loom_telemetry:span(Options, workflow_get, fun() -> Value end)),
        ?assertError(private_error, loom_telemetry:span(Options, workflow_get, fun() -> error(private_error) end)),
        ?assertThrow(private_throw, loom_telemetry:span(Options, workflow_get, fun() -> throw(private_throw) end)),
        ?assertExit(private_exit, loom_telemetry:span(Options, workflow_get, fun() -> exit(private_exit) end)),
        {ok, #{series := Rows}} = loom_telemetry:query(Options#{instance_id => <<"fixture">>,
            authorization => #{module => ?MODULE, options => #{}}}, context()),
        ?assertMatch(#{count := 4, ok_count := 1, exception_count := 3}, find(get, Rows)),
        Table = maps:get(table, State), true = ets:delete(Table),
        ?assertEqual(Value, loom_telemetry:span(Options, workflow_get, fun() -> Value end)),
        ?assertError(original_error, loom_telemetry:span(Options, workflow_get, fun() -> error(original_error) end)),
        ?assertMatch({ok, #{status := unavailable, series := []}}, loom_telemetry:query(
            Options#{instance_id => <<"fixture">>, authorization => #{module => ?MODULE, options => #{}}}, context()))
    after catch ets:delete(maps:get(table, State)) end.

concurrency_and_cardinality_test_() -> {timeout, 15, fun() -> with_instance(true, fun(I, _) ->
    O = loom_instance:options(I), Parent = self(),
    Workers = [spawn_monitor(fun() ->
        [loom_telemetry:span(O, workflow_list, fun() -> {ok, #{}} end) || _ <- lists:seq(1, 500)],
        Parent ! done
    end) || _ <- lists:seq(1, 16)],
    [begin {ok, #{series := Rows}} = query(I), [valid_row(R) || R <- Rows] end || _ <- lists:seq(1, 50)],
    [receive {'DOWN', Ref, process, Pid, normal} -> ok after 5000 -> error(writer_timeout) end || {Pid, Ref} <- Workers],
    [receive done -> ok after 0 -> error(missing_done) end || _ <- Workers],
    {ok, #{series := Final}} = query(I), ?assertMatch(#{count := 8000}, find(list, Final)),
    [loom_query:get(I, context(), #{schema_version => 1, workflow_id => integer_to_binary(N)}) || N <- lists:seq(1, 100)],
    ?assertEqual(20, ets:info(maps:get(table, maps:get(telemetry, O)), size)),
    with_instance(true, fun(Other, _) ->
        {ok, #{series := Empty}} = query(Other), ?assert(lists:all(fun(R) -> maps:get(count, R) =:= 0 end, Empty))
    end)
end) end}.

bounded_counters_test() -> with_instance(true, fun(I, _) ->
    O = loom_instance:options(I), Table = maps:get(table, maps:get(telemetry, O)),
    ets:update_element(Table, workflow_list, {5, 9007199254740991}),
    loom_telemetry:span(O, workflow_list, fun() -> timer:sleep(1), {ok, #{}} end),
    ?assertMatch({ok, #{status := counter_limit_exceeded, series := []}}, query(I)),
    [loom_telemetry:span(O, workflow_list, fun() -> {ok, #{}} end) || _ <- lists:seq(1, 10)],
    [Row] = ets:lookup(Table, workflow_list), ?assertEqual(9007199254740992, element(5, Row))
end).

configuration_and_reset_test() ->
    [?assertEqual({error, invalid_instance_options}, loom_instance:start_link(#{id => <<"invalid-telemetry">>, telemetry => Bad}))
        || Bad <- [undefined, #{}, 1, <<"true">>]],
    with_instance(false, fun(I, _) -> ?assertMatch({ok, #{status := not_configured, series := []}}, query(I)) end),
    Ref = make_ref(), Parent = self(),
    with_instance(true, fun(I, _) ->
        O = loom_instance:options(I), Table = maps:get(table, maps:get(telemetry, O)),
        loom_telemetry:span(O, workflow_get, fun() -> {ok, #{}} end), Parent ! {Ref, Table}
    end),
    receive {Ref, Old} -> ?assertEqual(undefined, ets:info(Old)) end,
    with_instance(true, fun(I, _) -> {ok, #{series := Rows}} = query(I), ?assertMatch(#{count := 0}, find(get, Rows)) end).

valid_row(#{count := Count, ok_count := OK, error_count := Error, exception_count := Exception,
    duration_buckets := Buckets, duration_sum_us := Sum}) ->
    ?assertEqual(Count, OK + Error + Exception), ?assert(Sum >= 0),
    Ns = [maps:get(count, B) || B <- Buckets], ?assertEqual(lists:sort(Ns), Ns),
    ?assertMatch(#{le_us := infinity, count := Count}, lists:last(Buckets)).
find(Operation, Rows) -> hd([R || R <- Rows, maps:get(operation, R) =:= Operation]).
query(I) -> loom_query:telemetry(I, context(), #{schema_version => 1}).
context() -> #{schema_version => 1, scope => #{application => <<"private-app">>, tenant => <<"private-tenant">>, resource => <<"private-resource">>},
    actor => #{id => <<"private-actor">>, authority_ref => <<"private-authority">>}}.
with_instance(Enabled, Fun) ->
    T = ets:new(telemetry_policy, [public, set]),
    {ok, I} = loom_pg_test_instance:start_link(#{id => <<"telemetry-fixture">>, storage => ets, telemetry => Enabled,
        authorization => #{module => ?MODULE, options => #{table => T}}}), unlink(I),
    try Fun(I, T) after gen_server:stop(I), ets:delete(T) end.
authorize(_, _, _, Options) when map_size(Options) =:= 0 -> allow;
authorize(Action, _, _, #{table := T}) ->
    case ets:lookup(T, Action) of
        [{_, deny}] -> deny;
        [{_, revoke_after_check}] -> ets:insert(T, {Action, deny}), allow;
        _ -> allow
    end.
