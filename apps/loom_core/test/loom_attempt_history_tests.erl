%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

-module(loom_attempt_history_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("loom_store/include/loom_store.hrl").
-export([authorize/4]).

retained_history_test_() -> {timeout, 60, fun() ->
    Policy = ets:new(history_policy, [public, set]),
    {ok, I} = loom_pg_test_instance:start_link(#{id => <<"history-test">>, storage => ets,
        authorization => #{module => ?MODULE, options => #{policy => Policy}}, operations => #{}}),
    unlink(I),
    try
        Store = loom_services:store(loom_instance:options(I)),
        P = project(maps:get(instance_id, loom_instance:options(I))),
        ok = loom_store:put(Store, projects, P),
        %% Deliberately insert in reverse lexical order: attempt 10 follows 9.
        Records = [execution(N) || N <- lists:reverse(lists:seq(1, 12))],
        [ok = loom_pg_test_instance:put_execution(Store, E) || E <- Records],
        Q = #{schema_version => 1, workflow_id => <<"w">>, limit => 5},
        {ok, First} = loom_query:attempts(I, context(), Q),
        ?assertEqual([1,2,3,4,5], numbers(First)),
        ?assertEqual(13, maps:get(total_rows, First)),
        ?assertEqual(12, maps:get(total_attempts, First)),
        ?assertEqual(#{first => 100, last => 240}, maps:get(timing_bounds, First)),
        [#{attempt := A} | _] = maps:get(rows, First),
        ?assertEqual([attempt_id,duration_ms,finished_at_unix_ms,number,queued_at_unix_ms,started_at_unix_ms,status], lists:sort(maps:keys(A))),
        Next = Q#{cursor => maps:get(next_cursor, First)},
        {ok, Second} = loom_query:attempts(I, context(), Next),
        ?assertEqual([6,7,8,9,10], numbers(Second)),
        {ok, Back} = loom_query:attempts(I, context(), Q#{cursor => maps:get(previous_cursor, Second)}),
        ?assertEqual(maps:get(rows, First), maps:get(rows, Back)),
        {ok, Last} = loom_query:attempts(I, context(), Q#{cursor => maps:get(next_cursor, Second)}),
        ?assertEqual([11,12], numbers(Last)),
        ?assertMatch(#{step := <<"gate">>, attempt := null}, lists:last(maps:get(rows, Last))),
        ?assertEqual(null, maps:get(next_cursor, Last)),
        %% Timestamps and status can change without invalidating membership.
        E6 = execution(6), ok = loom_store:put(Store, executions, E6#execution{status = uncertain, finished_at = undefined}),
        {ok, Changed} = loom_query:attempts(I, context(), Next),
        ?assertMatch([#{attempt := #{number := 6, status := uncertain, finished_at_unix_ms := null}} | _], maps:get(rows, Changed)),
        ok = loom_store:put(Store, executions, execution(13)),
        ?assertMatch({error, #{code := stale_cursor}}, loom_query:attempts(I, context(), Next)),
        ok = loom_store:delete(Store, executions, <<"attempt-13">>),
        ok = loom_store:delete(Store, executions, <<"attempt-1">>),
        ?assertMatch({error, #{code := stale_cursor}}, loom_query:attempts(I, context(), Next)),
        ?assertMatch({error, #{code := query_limit_exceeded}}, loom_query:attempts(I, context(), Q#{attempt_scan_limit => 5})),
        ?assertMatch({error, #{code := invalid_cursor}}, loom_query:attempts(I, context(), Q#{cursor => <<"bad">>})),
        ?assertMatch({error, #{code := invalid_cursor}}, loom_query:attempts(I, context(), Next#{limit => 4})),
        [ ?assertMatch({error, #{code := invalid_input}}, loom_query:attempts(I, context(), Bad)) || Bad <-
            [Q#{limit => 0}, Q#{limit => 101}, Q#{attempt_scan_limit => 10001}, Q#{cursor => binary:copy(<<"x">>,1025)}, Q#{unknown => true}]],
        Foreign = (context())#{scope => #{application => <<"app">>, tenant => <<"other">>, resource => <<"r">>}},
        ?assertMatch({error, #{code := not_found}}, loom_query:attempts(I, Foreign, Next)),
        OtherP = P#project{id = <<"other">>}, ok = loom_store:put(Store, projects, OtherP),
        ?assertMatch({error, #{code := invalid_cursor}}, loom_query:attempts(I, context(), Next#{workflow_id => <<"other">>})),
        ets:insert(Policy, {read, deny}),
        ?assertMatch({error, #{code := forbidden}}, loom_query:attempts(I, context(), Next))
    after gen_server:stop(I), ets:delete(Policy) end
end}.

project(Instance) -> #project{id = <<"w">>, status = completed, created_at = 100,
    planning_context = #{workflow => #{instance_id => Instance, context => context(), revision => 1,
        created_at => 100, definition => #{steps => [#{id => <<"operation">>, kind => operation}, #{id => <<"gate">>, kind => gate}]},
        task_ids => #{<<"operation">> => <<"task">>, <<"gate">> => <<"gate-task">>},
        statuses => #{<<"task">> => completed, <<"gate-task">> => waiting_gate}}}}.
execution(N) -> #execution{id = <<"attempt-",(integer_to_binary(N))/binary>>, project_id = <<"w">>, task_id = <<"task">>,
    attempt = N, status = completed, queued_at = 100+N*10, started_at = 105+N*10, finished_at = 120+N*10,
    duration_ms = 15, output = <<"private log">>, result = #{private => <<"never project">>}}.
numbers(Page) -> [maps:get(number,A) || #{attempt := A} <- maps:get(rows,Page), is_map(A)].
context() -> #{schema_version => 1, scope => #{application => <<"app">>, tenant => <<"t">>, resource => <<"r">>},
    actor => #{id => <<"operator">>, authority_ref => <<"grant">>}}.
authorize(Action, _, _, #{policy := Policy}) -> case ets:member(Policy, Action) of true -> deny; false -> allow end.
