%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

-module(loom_approval_timing_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("loom_store/include/loom_store.hrl").
-export([authorize/4]).

boundaries_and_reentry_test() ->
    W0 = metadata(),
    W1 = advance(W0, waiting_gate, 100, 2),
    ?assertMatch(#{state := open, started_at_unix_ms := 100, finished_at_unix_ms := null,
        duration_ms := null, occurrence := 1, earlier_history_unknown := false}, projection(W1)),
    W2 = advance(W1, waiting_gate, 200, 3),
    ?assertEqual(projection(W1), projection(W2)),
    W3 = advance(W2, cancelled, 300, 4),
    ?assertMatch(#{state := closed, duration_ms := 200, exit_status := cancelled,
        start_revision := 2, finish_revision := 4}, projection(W3)),
    W4 = advance(W3, waiting_dependencies, 400, 5),
    ?assertEqual(projection(W3), projection(W4)),
    W5 = advance(W4, waiting_gate, 500, 6),
    ?assertMatch(#{state := open, started_at_unix_ms := 500, finished_at_unix_ms := null,
        occurrence := 2, omitted_occurrences := 1}, projection(W5)).

legacy_and_clock_test() ->
    Legacy = (maps:remove(approval_timing_version, metadata()))#{statuses => #{<<"gate-task">> => waiting_gate}},
    ?assertMatch(#{state := not_recorded, earlier_history_unknown := true}, projection(Legacy)),
    ?assertEqual(not_recorded, maps:get(state, projection(advance(Legacy, waiting_gate, 100, 2)))),
    ?assertMatch(#{state := closed, started_at_unix_ms := null, finished_at_unix_ms := 200,
        duration_ms := null, earlier_history_unknown := true}, projection(advance(Legacy, completed, 200, 3))),
    Open = advance(metadata(), waiting_gate, 100, 2),
    ?assertMatch(#{duration_ms := null, started_at_unix_ms := 100, finished_at_unix_ms := 90},
        projection(advance(Open, completed, 90, 3))),
    ?assertMatch(#{duration_ms := 0}, projection(advance(Open, completed, 100, 3))).

bounded_latest_wait_test() ->
    W = lists:foldl(fun(N, Acc) ->
        advance(advance(Acc, waiting_gate, N*10, N*2), cancelled, N*10+5, N*2+1)
    end, metadata(), lists:seq(1, 1000)),
    ?assertEqual(1, map_size(maps:get(approval_waits, W))),
    ?assertMatch(#{occurrence := 1000, omitted_occurrences := 999, duration_ms := 5}, projection(W)),
    ?assert(byte_size(term_to_binary(maps:get(approval_waits, W))) < 30000).

atomic_retention_test_() -> {timeout, 60, fun() ->
    {ok, I} = loom_pg_test_instance:start_link(#{id => <<"approval-timing">>, storage => ets,
        event_history_limit => 1, authorization => #{module => ?MODULE, options => #{}}, operations => #{}}),
    unlink(I),
    try
        %% Let start-up recovery finish first: run late, it would pick up the
        %% active run written below and save it alongside this test.
        ok = gen_server:call(loom_instance:service(I, loom_instance_recovery), ready),
        Options = loom_instance:options(I), Store = loom_services:store(Options),
        {ok, [D]} = file:consult("test/fixtures/embedded_workflow.term"),
        Command = #{schema_version => 1, command_id => <<"timing">>, host_run_id => <<"timing">>, definition => D, input => #{}},
        P = loom_workflow:build(Options, context(), Command), W = loom_workflow:metadata(P),
        Ids = maps:get(task_ids, W), Task = maps:get(<<"accept">>, Ids),
        Initial = maps:from_list([{Id, waiting_dependencies} || Id <- maps:values(Ids)]),
        Submitted = loom_workflow:save(P, Initial, Options, workflow_submitted, #{}),
        Open = loom_workflow:save(Submitted, Initial#{Task => waiting_gate}, Options, task_status_changed, #{}),
        Wait = loom_approval_timing:projection(loom_workflow:metadata(Open), Task),
        [StartedEvent] = loom_store:list_events(Store, P#project.id),
        ?assertEqual(StartedEvent#event.at, maps:get(started_at_unix_ms, Wait)),
        ?assertEqual(2, maps:get(start_revision, Wait)),
        ?assertError(rollback_wait, loom_store:transaction(Store, fun() ->
            _ = loom_workflow:save(Open, Initial#{Task => completed}, Options, workflow_gate_decided, #{}),
            error(rollback_wait)
        end)),
        ?assertEqual({ok, Open}, loom_store:get(Store, projects, P#project.id)),
        Closed = loom_workflow:save(Open, Initial#{Task => rejected}, Options, workflow_gate_decided, #{}),
        End = loom_approval_timing:projection(loom_workflow:metadata(Closed), Task),
        [EndEvent] = loom_store:list_events(Store, P#project.id),
        ?assertEqual(EndEvent#event.at, maps:get(finished_at_unix_ms, End)),
        ?assertEqual(3, maps:get(finish_revision, End)),
        %% A later event expires both boundaries; the independent projection remains.
        Later = loom_workflow:save(Closed, Initial#{Task => rejected}, Options, workflow_updated, #{}),
        Query = #{schema_version => 1, workflow_id => P#project.id, limit => 2},
        {ok, Page1} = loom_query:attempts(I, context(), Query),
        {ok, Page2} = loom_query:attempts(I, context(), Query#{cursor => maps:get(next_cursor, Page1)}),
        ?assertMatch([#{kind := gate, attempt := null, approval_wait := #{state := closed, exit_status := rejected}}], maps:get(rows, Page2)),
        ?assertEqual(End, maps:get(approval_wait, hd(maps:get(rows, Page2)))),
        ?assert(maps:get(last, maps:get(timing_bounds, Page1)) >= maps:get(finished_at_unix_ms, End)),
        ?assertEqual({ok, Later}, loom_store:get(Store, projects, P#project.id)),
        ?assertEqual(1, length(loom_store:list_events(Store, P#project.id))),
        %% Durable encoding is backward compatible: old maps have no timing fields.
        ?assertEqual(Later, loom_pg_records:decode(loom_pg_records:encode(Later)))
    after gen_server:stop(I) end
end}.

metadata() -> #{approval_timing_version => 1, definition => #{steps => [#{id => <<"gate">>, kind => gate}]},
    task_ids => #{<<"gate">> => <<"gate-task">>}, statuses => #{<<"gate-task">> => waiting_dependencies}}.
advance(W, Status, At, Rev) ->
    Statuses = #{<<"gate-task">> => Status},
    (loom_approval_timing:advance(W, W, Statuses, At, Rev))#{statuses => Statuses}.
projection(W) -> loom_approval_timing:projection(W, <<"gate-task">>).
context() -> #{schema_version => 1, scope => #{application => <<"test">>, tenant => <<"t">>, resource => <<"r">>},
    actor => #{id => <<"operator">>, authority_ref => <<"grant">>}}.
authorize(_, _, _, _) -> allow.
