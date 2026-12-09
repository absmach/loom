%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

-module(loom_dependency_timing_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("loom_store/include/loom_store.hrl").
-export([authorize/4]).

boundaries_and_coverage_test() ->
    W0 = metadata(), W1 = advance(W0, waiting_dependencies, 100, 1),
    ?assertEqual([<<"child-task">>], maps:keys(maps:get(dependency_waits, W1))),
    ?assertMatch(#{state := open, start_revision := 1, started_at_unix_ms := 100,
        duration_ms := null, earlier_history_unknown := false}, projection(W1)),
    W2 = advance(W1, waiting_dependencies, 200, 2),
    ?assertEqual(projection(W1), projection(W2)),
    W3 = advance(W2, ready, 300, 3),
    ?assertMatch(#{state := closed, duration_ms := 200, exit_status := ready}, projection(W3)),
    %% Later attempts/status updates must not reuse or extend a previous wait.
    ?assertEqual(projection(W3), projection(advance(W3, running, 400, 4))),
    W4 = advance(W3, waiting_dependencies, 500, 5),
    ?assertMatch(#{state := open, occurrence := 2, omitted_occurrences := 1,
        started_at_unix_ms := 500, finished_at_unix_ms := null}, projection(W4)),
    lists:foreach(fun(Status) ->
        ?assertMatch(#{state := closed, exit_status := Status, duration_ms := 100},
            projection(advance(W4, Status, 600, 6)))
    end, [waiting_gate, cancelled, uncertain, failed]),
    Legacy = maps:remove(dependency_timing_version, W0#{statuses => #{<<"child-task">> => waiting_dependencies}}),
    ?assertMatch(#{state := not_recorded, earlier_history_unknown := true}, projection(Legacy)),
    ?assertMatch(#{started_at_unix_ms := null, finished_at_unix_ms := 700, duration_ms := null,
        earlier_history_unknown := true}, projection(advance(Legacy, ready, 700, 7))),
    ?assertMatch(#{duration_ms := null}, projection(advance(W1, ready, 90, 2))),
    ?assertMatch(#{duration_ms := 0}, projection(advance(W1, ready, 100, 2))),
    Repeated = lists:foldl(fun(N, W) ->
        advance(advance(W, waiting_dependencies, N*10, N*2), ready, N*10+5, N*2+1)
    end, W0, lists:seq(1, 1000)),
    ?assertEqual(1, map_size(maps:get(dependency_waits, Repeated))),
    ?assertMatch(#{occurrence := 1000, omitted_occurrences := 999}, projection(Repeated)),
    ?assert(byte_size(term_to_binary(maps:get(dependency_waits, Repeated))) < 30000).

retained_occurrences_and_links_test() ->
    W1 = advance(metadata(), waiting_dependencies, 100, 1),
    W2 = advance(W1, ready, 200, 2),
    W3 = loom_wait_timing:bind_attempt(W2, <<"child-task">>, <<"attempt-1">>),
    ?assertEqual(W3, loom_wait_timing:bind_attempt(W3, <<"child-task">>, <<"retry-2">>)),
    W4 = advance(advance(W3, waiting_dependencies, 300, 3), ready, 400, 4),
    W5 = loom_wait_timing:bind_attempt(W4, <<"child-task">>, <<"attempt-3">>),
    [First, Second] = loom_wait_timing:history(W5, <<"child-task">>, dependency),
    ?assertMatch(#{occurrence := 1, attempt_id := <<"attempt-1">>, duration_ms := 100}, First),
    ?assertMatch(#{occurrence := 2, attempt_id := <<"attempt-3">>, duration_ms := 100}, Second),
    ?assertNotEqual(maps:get(wait_id, First), maps:get(wait_id, Second)),
    ?assertMatch(#{retained_count := 2, omitted_occurrences := 0}, loom_wait_timing:coverage(W5, <<"child-task">>, dependency)),
    %% V1 data retains its known latest occurrence without inventing old boundaries or links.
    LegacyWait = #{count => 8, entered_at => 10, exited_at => 20, entered_revision => 1,
        exited_revision => 2, exit_status => ready},
    Legacy = (metadata())#{dependency_waits => #{<<"child-task">> => LegacyWait}, statuses => #{<<"child-task">> => ready}},
    ?assertEqual(Legacy, loom_wait_timing:bind_attempt(Legacy, <<"child-task">>, <<"no-inference">>)),
    Upgraded = advance(Legacy, waiting_dependencies, 500, 9),
    ?assertMatch(#{retained_count := 2, occurrence_count := 9, omitted_occurrences := 7},
        loom_wait_timing:coverage(Upgraded, <<"child-task">>, dependency)),
    ?assertEqual([8,9], [maps:get(occurrence, X) || X <- loom_wait_timing:history(Upgraded, <<"child-task">>, dependency)]),
    Repeated = lists:foldl(fun(N, W) ->
        advance(advance(W, waiting_dependencies, N*10, N*2), ready, N*10+5, N*2+1)
    end, metadata(), lists:seq(1, 100)),
    ?assertMatch(#{retained_count := 64, occurrence_count := 100, omitted_occurrences := 36},
        loom_wait_timing:coverage(Repeated, <<"child-task">>, dependency)),
    ?assertEqual(lists:seq(37,100), [maps:get(occurrence, X) || X <- loom_wait_timing:history(Repeated, <<"child-task">>, dependency)]).

aggregate_retention_envelope_test() ->
    Source = lists:foldl(fun(N, W) ->
        advance(advance(W, waiting_dependencies, N*10, N*2), ready, N*10+5, N*2+1)
    end, metadata(), lists:seq(1,100)),
    One = maps:get(<<"child-task">>, maps:get(dependency_waits, Source)),
    Waits = maps:from_list([{integer_to_binary(N), One} || N <- lists:seq(1,16)]),
    W = loom_wait_timing:retain(Source#{dependency_waits => Waits}),
    Retained = maps:get(dependency_waits, W),
    ?assertEqual(16, map_size(Retained)),
    ?assertEqual(256, lists:sum([length(maps:get(history, V)) || V <- maps:values(Retained)])),
    [?assertEqual(100, maps:get(count, V)) || V <- maps:values(Retained)],
    ?assertEqual(W, loom_pg_records:decode(loom_pg_records:encode(W))).

atomic_paging_test_() -> {timeout, 60, fun() ->
    {ok, I} = loom_pg_test_instance:start_link(#{id => <<"dependency-timing">>, storage => ets,
        event_history_limit => 1, authorization => #{module => ?MODULE, options => #{}}, operations => #{}}),
    unlink(I),
    try
        O = loom_instance:options(I), Store = loom_services:store(O),
        {ok, [D]} = file:consult("test/fixtures/embedded_workflow.term"),
        P = loom_workflow:build(O, context(), #{schema_version => 1, command_id => <<"timing">>,
            host_run_id => <<"timing">>, definition => D, input => #{}}),
        W = loom_workflow:metadata(P), Ids = maps:get(task_ids, W), Review = maps:get(<<"review">>, Ids),
        Initial = maps:from_list([{Id, waiting_dependencies} || Id <- maps:values(Ids)]),
        Open = loom_workflow:save(P, Initial, O, workflow_submitted, #{}),
        Q = #{schema_version => 1, workflow_id => P#project.id, limit => 1},
        {ok, First} = loom_query:attempts(I, context(), Q),
        ?assertEqual(3, maps:get(total_rows, First)),
        ?assertEqual(0, maps:get(total_attempts, First)),
        Next = Q#{cursor => maps:get(next_cursor, First)},
        {ok, Page2} = loom_query:attempts(I, context(), Next),
        [WaitRow] = maps:get(step_timings, Page2),
        ?assertEqual(1, length(maps:get(step_timings, First))),
        {ok, Page3} = loom_query:attempts(I, context(), Q#{cursor => maps:get(next_cursor, Page2)}),
        [Gate] = maps:get(rows, Page3),
        ?assertMatch(#{step := <<"review">>,
            dependency_wait := #{state := open}}, WaitRow),
        ?assertMatch(#{step := <<"accept">>, approval_wait := _}, Gate),
        Wait = maps:get(dependency_wait, WaitRow), [Event] = loom_store:list_events(Store, P#project.id),
        ?assertEqual(Event#event.at, maps:get(started_at_unix_ms, Wait)),
        ?assertError(rollback_wait, loom_store:transaction(Store, fun() ->
            loom_workflow:save(Open, Initial#{Review => ready}, O, task_status_changed, #{}), error(rollback_wait)
        end)),
        ?assertEqual({ok, Open}, loom_store:get(Store, projects, P#project.id)),
        Closed = loom_workflow:save(Open, Initial#{Review => ready}, O, task_status_changed, #{}),
        End = loom_wait_timing:projection(loom_workflow:metadata(Closed), Review, dependency),
        [Ended] = loom_store:list_events(Store, P#project.id),
        ?assertEqual(Ended#event.at, maps:get(finished_at_unix_ms, End)),
        %% Pruning the transition events never prunes wait metadata or changes row identity.
        Later = loom_workflow:save(Closed, Initial#{Review => running}, O, workflow_updated, #{}),
        {ok, Updated} = loom_query:attempts(I, context(), Next),
        ?assertEqual(End, maps:get(dependency_wait, hd(maps:get(step_timings, Updated)))),
        ?assert(maps:get(last, maps:get(timing_bounds, Updated)) >= maps:get(finished_at_unix_ms, End)),
        ?assertEqual({ok, Later}, loom_store:get(Store, projects, P#project.id)),
        ?assertEqual(Later, loom_pg_records:decode(loom_pg_records:encode(Later))),
        Reopened = loom_workflow:save(Later, Initial, O, workflow_updated, #{}),
        {ok, RepeatedPage} = loom_query:attempts(I, context(), Next),
        ?assertMatch(#{occurrence := 2, omitted_occurrences := 1, state := open},
            maps:get(dependency_wait, hd(maps:get(step_timings, RepeatedPage)))),
        ?assertEqual({ok, Reopened}, loom_store:get(Store, projects, P#project.id)),
        {ok, WithWaits} = loom_query:attempts(I, context(), Q#{include_waits => true, limit => 100}),
        ReviewWaits = [V || #{step := <<"review">>, wait := V} <- maps:get(rows, WithWaits)],
        ?assertEqual(2, length(ReviewWaits)),
        ?assertEqual([1,2], [maps:get(occurrence, V) || V <- ReviewWaits]),
        {ok, WaitFirst} = loom_query:attempts(I, context(), Q#{include_waits => true}),
        ?assertMatch({error, #{code := invalid_cursor}}, loom_query:attempts(I, context(), Q#{cursor => maps:get(next_cursor, WaitFirst)})),
        ?assertMatch({error, _}, loom_query:attempts(I, context(), Q#{include_waits => <<"true">>})),
        ?assertEqual(1, length(loom_store:list_events(Store, P#project.id))),
        %% The latest wait is included once, even with multiple retained retries.
        [ok = loom_pg_test_instance:put_execution(Store, #execution{id = <<"retry-", (integer_to_binary(N))/binary>>,
            project_id = P#project.id, task_id = Review, attempt = N, status = completed}) || N <- [1,2]],
        {ok, Retried} = loom_query:attempts(I, context(), Q#{limit => 10}),
        ReviewRows = [R || R = #{step := <<"review">>} <- maps:get(rows, Retried)],
        [Older, Latest] = ReviewRows,
        ?assertNot(maps:is_key(dependency_wait, Older)),
        ?assertNot(maps:is_key(dependency_wait, Latest)),
        [ReviewTiming] = [T || T = #{step := <<"review">>} <- maps:get(step_timings, Retried)],
        ?assertMatch(#{retained_attempt_count := 2, dependency_wait := #{occurrence := 2}}, ReviewTiming),
        %% The same independent wait accompanies either retry page.
        {ok, RetryFirst} = loom_query:attempts(I, context(), Q),
        {ok, RetryOlder} = loom_query:attempts(I, context(), Q#{cursor => maps:get(next_cursor, RetryFirst)}),
        {ok, RetryLatest} = loom_query:attempts(I, context(), Q#{cursor => maps:get(next_cursor, RetryOlder)}),
        ?assertEqual([ReviewTiming], maps:get(step_timings, RetryOlder)),
        ?assertEqual([ReviewTiming], maps:get(step_timings, RetryLatest)),
        ?assertEqual(4, maps:get(total_rows, Retried)),
        ?assertEqual(2, maps:get(total_attempts, Retried)),
        ?assertMatch({error, #{code := stale_cursor}}, loom_query:attempts(I, context(), Next))
    after gen_server:stop(I) end
end}.

paged_wait_membership_and_atomic_link_test_() -> {timeout, 60, fun() ->
    {ok, I} = loom_pg_test_instance:start_link(#{id => <<"wait-pages">>, storage => ets,
        authorization => #{module => ?MODULE, options => #{}}, operations => #{}}),
    unlink(I),
    try
        O = loom_instance:options(I), Store = loom_services:store(O),
        {ok, [D]} = file:consult("test/fixtures/embedded_workflow.term"),
        P = loom_workflow:build(O, context(), #{schema_version => 1, command_id => <<"pages">>,
            host_run_id => <<"pages">>, definition => D, input => #{}}),
        Ids = maps:get(task_ids, loom_workflow:metadata(P)), Task = maps:get(<<"review">>, Ids),
        Initial = maps:from_list([{Id, waiting_dependencies} || Id <- maps:values(Ids)]),
        Open = loom_workflow:save(P, Initial, O, workflow_submitted, #{}),
        Ready = loom_workflow:save(Open, Initial#{Task => ready}, O, task_status_changed, #{}),
        ok = loom_store:put(Store, tasks, #task{id = Task, project_id = P#project.id, status = ready}),
        E = #execution{id = <<"linked-admission">>, project_id = P#project.id, task_id = Task,
            status = queued, queued_at = erlang:system_time(millisecond)},
        ?assertError(rollback_link, loom_store:transaction(Store, fun() ->
            loom_workflow:save(Ready, Initial#{Task => ready}, O, operation_queued, #{}, [{executions, E}]),
            error(rollback_link)
        end)),
        ?assertEqual({ok, Ready}, loom_store:get(Store, projects, P#project.id)),
        ?assertEqual({error, not_found}, loom_store:get(Store, executions, E#execution.id)),
        Linked = loom_workflow:save(Ready, Initial#{Task => ready}, O, operation_queued, #{}, [{executions, E}]),
        [Wait] = loom_wait_timing:history(loom_workflow:metadata(Linked), Task, dependency),
        ?assertEqual(E#execution.id, maps:get(attempt_id, Wait)),
        Q = #{schema_version => 1, workflow_id => P#project.id, limit => 1, include_waits => true},
        {ok, First} = loom_query:attempts(I, context(), Q),
        Cursor = maps:get(next_cursor, First),
        {ok, Second} = loom_query:attempts(I, context(), Q#{cursor => Cursor}),
        ?assertMatch([#{wait := #{occurrence := 1}}], maps:get(rows, Second)),
        Reopened = loom_workflow:save(Linked, Initial, O, workflow_updated, #{}),
        ?assertMatch({error, #{code := stale_cursor}}, loom_query:attempts(I, context(), Q#{cursor => Cursor})),
        {ok, Restart} = loom_query:attempts(I, context(), Q),
        Next = maps:get(next_cursor, Restart),
        _ = loom_workflow:save(Reopened, Initial#{Task => cancelled}, O, task_status_changed, #{}),
        ?assertMatch({ok, _}, loom_query:attempts(I, context(), Q#{cursor => Next})),
        All = wait_pages(I, Q, <<>>, []),
        Identities = [maps:get(wait_id, V) || #{wait := V} <- All],
        ?assertEqual(length(Identities), length(lists:usort(Identities))),
        ?assertEqual(3, length(Identities)),
        ?assertEqual(5, length(All))
    after gen_server:stop(I) end
end}.

wait_pages(I, Q, Cursor, Acc) ->
    {ok, Page} = loom_query:attempts(I, context(), Q#{cursor => Cursor}),
    Next = Acc ++ maps:get(rows, Page),
    case maps:get(next_cursor, Page) of null -> Next; C -> wait_pages(I, Q, C, Next) end.

metadata() -> #{dependency_timing_version => 1,
    definition => #{steps => [#{id => <<"root">>, kind => operation, dependencies => []},
        #{id => <<"child">>, kind => operation, dependencies => [<<"root">>]}]},
    task_ids => #{<<"root">> => <<"root-task">>, <<"child">> => <<"child-task">>}, statuses => #{}}.
advance(W, Status, At, Revision) ->
    Statuses = #{<<"root-task">> => waiting_dependencies, <<"child-task">> => Status},
    (loom_wait_timing:advance(W, W, Statuses, At, Revision, dependency))#{statuses => Statuses}.
projection(W) -> loom_wait_timing:projection(W, <<"child-task">>, dependency).
context() -> #{schema_version => 1, scope => #{application => <<"test">>, tenant => <<"t">>, resource => <<"r">>},
    actor => #{id => <<"operator">>, authority_ref => <<"grant">>}}.
authorize(_, _, _, _) -> allow.
