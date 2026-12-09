%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

-module(loom_timezone_tests).
-include_lib("eunit/include/eunit.hrl").

at(Y, M, D, H, Min) ->
    (calendar:datetime_to_gregorian_seconds({{Y,M,D},{H,Min,0}}) - 62167219200) * 1000.
cron(E) -> {ok, C} = loom_cron:parse(E), C.
rules(Z) -> {ok, R} = loom_timezone:rules(Z), R.
next(E, T, Z) -> loom_timezone:next(cron(E), T, rules(Z)).

paris_gap_and_fold_test() ->
    E = <<"30 2 * * *">>, Z = <<"Europe/Paris">>,
    ?assertEqual(at(2026,3,30,0,30), next(E, at(2026,3,29,0,0), Z)),
    A = at(2026,10,25,0,30), B = at(2026,10,25,1,30),
    ?assertEqual(A, next(E, A, Z)),
    ?assertEqual(B, next(E, A + 1, Z)),
    ?assertEqual(at(2026,10,26,1,30), next(E, B + 1, Z)),
    ?assertEqual({2, B}, loom_timezone:count(cron(E), A, B, rules(Z))).

new_york_test() ->
    Z = <<"America/New_York">>,
    ?assertEqual(at(2026,3,9,6,30), next(<<"30 2 * * *">>, at(2026,3,8,5,0), Z)),
    ?assertEqual(at(2026,11,1,6,30), next(<<"30 1 * * *">>, at(2026,11,1,5,30) + 1, Z)).

half_hour_and_quarter_hour_test() ->
    Z = <<"Australia/Lord_Howe">>,
    ?assertEqual(at(2026,4,4,15,15), next(<<"45 1 * * *">>, at(2026,4,4,14,45) + 1, Z)),
    ?assertEqual(at(2026,10,4,15,15), next(<<"15 2 * * *">>, at(2026,10,3,13,0), Z)),
    ?assertEqual(at(2026,10,8,3,15), next(<<"0 9 * * *">>, at(2026,10,8,0,0), <<"Asia/Kathmandu">>)).

skipped_date_test() ->
    %% Samoa skipped December 30, 2011 entirely.
    ?assertEqual(at(2011,12,30,19,0), next(<<"0 9 * * *">>, at(2011,12,29,19,0) + 1, <<"Pacific/Apia">>)).

coalesce_skip_and_restart_test() ->
    A = at(2026,10,25,0,30), B = at(2026,10,25,1,30),
    Template = #{cron => <<"30 2 * * *">>, timezone => <<"Europe/Paris">>,
        start_at_unix_ms => A, misfire => coalesce, misfire_grace_ms => 1000},
    S = #{next_due => A, template => Template, timezone_rules => rules(<<"Europe/Paris">>)},
    ?assertEqual(A, loom_schedule_time:first(Template)),
    ?assertMatch(#{missed_count := 1, scheduled_for_unix_ms := B, status := pending}, loom_schedule_time:due(S,B)),
    ?assertMatch(#{missed_count := 2, status := skipped}, loom_schedule_time:due(S#{template => Template#{misfire => skip}},B+1001)),
    Plan = loom_schedule_time:due(S,A),
    {ok, Encoded} = loom_pg_codec:encode(S#{next_due => maps:get(next_due,Plan)}),
    {ok, Restored} = loom_pg_codec:decode(Encoded),
    ?assertEqual(not_due, loom_schedule_time:due(Restored,A)),
    ?assertMatch(#{missed_count := 0, scheduled_for_unix_ms := B},loom_schedule_time:due(Restored,B)),
    %% The retained periods are authoritative, even if the bundled database changes.
    Fixed = Restored#{timezone_rules => #{version => <<"fixture">>, periods => [[0,7258118400000,0]]}},
    ?assertEqual(at(2026,10,26,2,30), maps:get(next_due, loom_schedule_time:due(Fixed,at(2026,10,25,2,30)))).

long_catchup_and_range_test() ->
    E = <<"* * * * *">>, A = at(2000,1,1,0,0), B = at(2100,1,1,0,0),
    ?assertEqual({(B-A) div 60000 + 1,B}, loom_timezone:count(cron(E),A,B,rules(<<"Europe/Paris">>))),
    ?assertEqual(0, next(E,0,<<"America/New_York">>)),
    ?assertEqual(null, next(E,loom_cron:max_time()+1,<<"Asia/Kathmandu">>)),
    ?assertEqual(at(2199,12,31,23,59),next(E,at(2199,12,31,23,59),<<"America/New_York">>)),
    ?assertEqual(at(2199,12,31,23,59),next(E,at(2199,12,31,23,59),<<"Pacific/Kiritimati">>)),
    ?assertEqual({1,at(2199,12,31,23,59)},loom_timezone:count(cron(E),at(2199,12,31,23,59),loom_cron:max_time(),rules(<<"Pacific/Kiritimati">>))),
    ?assertEqual({0,null},loom_timezone:count(cron(E),B,A,rules(<<"UTC">>))).

catalogue_and_validation_test() ->
    ?assert(length(loom_timezone:names()) > 500),
    ?assertEqual({error,invalid_timezone},loom_timezone:rules(<<"../etc/passwd">>)),
    ?assertEqual({error,invalid_timezone},loom_timezone:rules(<<"Europe/Imaginary">>)),
    ?assertEqual({error,invalid_timezone},loom_timezone:rules(<<"localtime">>)).
