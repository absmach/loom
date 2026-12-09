%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

-module(loom_cron_tests).
-include_lib("eunit/include/eunit.hrl").

at(Y, Mo, D, H, Mi) ->
    (calendar:datetime_to_gregorian_seconds({{Y, Mo, D}, {H, Mi, 0}}) -
     calendar:datetime_to_gregorian_seconds({{1970, 1, 1}, {0, 0, 0}})) * 1000.

next_test() ->
    {ok, C} = loom_cron:parse(<<"0 */2 * * *">>),
    T = at(2026, 10, 1, 10, 0),
    ?assertEqual(T, loom_cron:next(C, T)),
    ?assertEqual(at(2026, 10, 1, 12, 0), loom_cron:next(C, T + 1)),
    ?assertEqual(at(2026, 10, 2, 0, 0), loom_cron:next(C, at(2026, 10, 1, 23, 0))),
    {ok, Leap} = loom_cron:parse(<<"0 0 29 2 *">>),
    ?assertEqual(at(2104, 2, 29, 0, 0), loom_cron:next(Leap, at(2096, 3, 1, 0, 0))),
    ?assertEqual(null, loom_cron:next(Leap, at(2199, 1, 1, 0, 0))).

calendar_semantics_test() ->
    {ok, C} = loom_cron:parse(<<"0 9 1,15 * 5">>),
    %% October 2, 2026 is Friday, even though it is neither the first nor fifteenth.
    ?assertEqual(at(2026, 10, 2, 9, 0), loom_cron:next(C, at(2026, 10, 1, 10, 0))),
    {ok, Sun0} = loom_cron:parse(<<"0 0 * * 0">>),
    {ok, Sun7} = loom_cron:parse(<<"0 0 * * 7">>),
    ?assertEqual(loom_cron:next(Sun0, at(2026, 10, 1, 0, 0)), loom_cron:next(Sun7, at(2026, 10, 1, 0, 0))),
    {ok, Step} = loom_cron:parse(<<"0-45/15 9-17 * * 1-5">>),
    ?assertEqual(at(2026, 10, 5, 9, 0), loom_cron:next(Step, at(2026, 10, 2, 18, 0))).

invalid_test() ->
    lists:foreach(fun(E) -> ?assertEqual({error, invalid_cron}, loom_cron:parse(E)) end,
      [<<>>, <<"* * * *">>, <<"* * * * * *">>, <<"60 * * * *">>, <<"*/0 * * * *">>,
       <<"1/2 * * * *">>, <<"0 0 31 2 *">>, <<"0 0 * 13 *">>, <<"0 0 * * 8">>,
       <<"1,,2 * * * *">>, <<"5-2 * * * *">>, <<"0 0 * * *; echo hello">>, <<"+1 * * * *">>]).

coalesce_test() ->
    {ok, C} = loom_cron:parse(<<"* * * * *">>),
    First = at(2026, 1, 1, 0, 0), Last = at(2026, 10, 1, 12, 0),
    ?assertEqual({(Last - First) div 60000 + 1, Last}, loom_cron:count(C, First, Last + 500)),
    S = #{next_due => First, template => #{cron => <<"* * * * *">>, misfire => coalesce, misfire_grace_ms => 0}},
    ?assertMatch(#{scheduled_for_unix_ms := Last, status := pending}, loom_schedule_time:due(S, Last + 500)),
    ?assertMatch(#{scheduled_for_unix_ms := Last, status := skipped}, loom_schedule_time:due(S#{template => (maps:get(template, S))#{misfire => skip}}, Last + 500)).

once_due_test() ->
    T = #{once => true, start_at_unix_ms => 1000, misfire => coalesce, misfire_grace_ms => 0, timezone => <<"UTC">>},
    ?assertEqual(1000, loom_schedule_time:first(T)),
    S = #{next_due => 1000, template => T},
    ?assertEqual(not_due, loom_schedule_time:due(S, 999)),
    ?assertMatch(#{status := pending, scheduled_for_unix_ms := 1000, missed_count := 0, next_due := null},
        loom_schedule_time:due(S, 50000)),
    Skip = S#{template => T#{misfire => skip, misfire_grace_ms => 100}},
    ?assertMatch(#{status := pending, next_due := null}, loom_schedule_time:due(Skip, 1100)),
    ?assertMatch(#{status := skipped, missed_count := 1, next_due := null}, loom_schedule_time:due(Skip, 1101)).
