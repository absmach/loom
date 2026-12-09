%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Numeric five-field calendar arithmetic; timezone conversion lives in loom_timezone.
%% Calendar traversal is bounded to 1970..2199; skip/coalesce counts whole days,
%% rather than replaying every missed minute after an outage.
-module(loom_cron).
-export([parse/1, next/2, count/3, max_time/0]).

max_time() -> 7258118399999. % 2199-12-31T23:59:59.999Z

parse(Text) when is_binary(Text), byte_size(Text) > 0, byte_size(Text) =< 256 ->
    try
        [M, H, D, Mo, W] = string:lexemes(binary_to_list(Text), " \t"),
        C = #{minutes => field(M, 0, 59), hours => field(H, 0, 23),
              days => field(D, 1, 31), months => field(Mo, 1, 12),
              weekdays => lists:usort([N rem 7 || N <- field(W, 0, 7)]),
              day_wild => lists:member($*, D), week_wild => lists:member($*, W)},
        %% Reject impossible dates, including February 30 when weekday is '*'.
        true = next(C, 1) =/= null,
        {ok, C}
    catch _:_ -> {error, invalid_cron} end;
parse(_) -> {error, invalid_cron}.

field(Text, Min, Max) ->
    Parts = string:split(Text, ",", all),
    true = length(Parts) =< Max - Min + 1,
    lists:usort(lists:append([part(P, Min, Max) || P <- Parts])).
part(Text, Min, Max) ->
    case string:split(Text, "/", all) of
        [Range] -> range(Range, Min, Max, 1);
        [Range, Step] ->
            N = number(Step), true = N > 0 andalso N =< Max - Min + 1,
            true = Range =:= "*" orelse lists:member($-, Range),
            range(Range, Min, Max, N)
    end.
range("*", Min, Max, Step) -> lists:seq(Min, Max, Step);
range(Text, Min, Max, Step) ->
    case string:split(Text, "-", all) of
        [One] -> N = number(One), true = N >= Min andalso N =< Max, [N];
        [A, B] ->
            Lo = number(A), Hi = number(B),
            true = Lo >= Min andalso Hi =< Max andalso Lo =< Hi,
            lists:seq(Lo, Hi, Step)
    end.
number(Text) ->
    true = Text =/= [] andalso lists:all(fun(N) -> N >= $0 andalso N =< $9 end, Text),
    list_to_integer(Text).

%% Inclusive lower bound, rounded up to a UTC minute.
next(C, At) when is_integer(At), At >= -86400000 ->
    case At > maps:get(calendar_max, C, max_time()) of
        true -> null;
        false ->
            Minute = ceil_minute(At),
            {Date, _} = calendar:system_time_to_universal_time(Minute * 60, second),
            Day = calendar:date_to_gregorian_days(Date),
            find_day(C, Day, Minute, 366 * 8 + 1)
    end.
find_day(_, _, _, 0) -> null;
find_day(C, Day, Minute, Remaining) ->
    Date = calendar:gregorian_days_to_date(Day),
    case (Day - epoch()) * 86400000 > maps:get(calendar_max, C, max_time()) of
        true -> null;
        false ->
            Base = (Day - epoch()) * 1440,
            Slots = case matches(C, Date) of
                true -> [Base + H * 60 + M || H <- maps:get(hours, C), M <- maps:get(minutes, C), Base + H * 60 + M >= Minute];
                false -> []
            end,
            case Slots of
                [First | _] -> First * 60000;
                [] -> find_day(C, Day + 1, Minute, Remaining - 1)
            end
    end.

%% Number and last slot in an inclusive range. Full days use cardinality only.
count(C, First, Last) ->
    A = ceil_minute(First), B = floor_div(min(Last, maps:get(calendar_max, C, max_time())), 60000),
    count_days(C, floor_div(A, 1440) + epoch(), floor_div(B, 1440) + epoch(), A, B, 0, null).
count_days(_, Day, End, _, _, N, Last) when Day > End -> {N, Last};
count_days(C, Day, End, A, B, N, Last) ->
    Base = (Day - epoch()) * 1440,
    {Count, Tail} = case matches(C, calendar:gregorian_days_to_date(Day)) of
        false -> {0, Last};
        true when Base >= A, Base + 1439 =< B ->
            {length(maps:get(hours, C)) * length(maps:get(minutes, C)),
             (Base + lists:last(maps:get(hours, C)) * 60 + lists:last(maps:get(minutes, C))) * 60000};
        true ->
            Slots = [Base + H * 60 + M || H <- maps:get(hours, C), M <- maps:get(minutes, C),
                      Base + H * 60 + M >= A, Base + H * 60 + M =< B],
            case Slots of [] -> {0, Last}; _ -> {length(Slots), lists:last(Slots) * 60000} end
    end,
    count_days(C, Day + 1, End, A, B, N + Count, Tail).
matches(C, {_, Month, Day} = Date) ->
    Dom = lists:member(Day, maps:get(days, C)),
    Dow = lists:member(calendar:day_of_the_week(Date) rem 7, maps:get(weekdays, C)),
    lists:member(Month, maps:get(months, C)) andalso
        case maps:get(day_wild, C) orelse maps:get(week_wild, C) of
            true -> Dom andalso Dow;
            false -> Dom orelse Dow
        end.
epoch() -> calendar:date_to_gregorian_days({1970, 1, 1}).

ceil_minute(T) -> -floor_div(-T, 60000).
floor_div(A, B) when A < 0 -> (A - B + 1) div B;
floor_div(A, B) -> A div B.
