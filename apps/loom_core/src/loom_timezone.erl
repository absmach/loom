%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Pinned IANA rules, independent of the host timezone and network access.
%% Schedules persist their offset periods so tzdb upgrades cannot change a cursor.
-module(loom_timezone).
-export([rules/1, next/3, count/4, version/0, names/0]).

version() -> maps:get(<<"version">>, database()).
names() -> lists:sort(maps:keys(maps:get(<<"zones">>, database()))).

rules(<<"UTC">>) -> {ok, #{version => <<"UTC">>, periods => [[0, loom_cron:max_time() + 1, 0]]}};
rules(Name) when is_binary(Name) ->
    DB = database(),
    case maps:find(Name, maps:get(<<"zones">>, DB)) of
        {ok, Transitions} ->
            {ok, #{version => maps:get(<<"version">>, DB),
                   periods => periods(Transitions, maps:get(<<"end">>, DB))}};
        error -> {error, invalid_timezone}
    end;
rules(_) -> {error, invalid_timezone}.

periods([[Start, Offset]], End) -> [[Start, End, Offset]];
periods([[Start, Offset], [Next, _] | _] = Rows, End) ->
    [[Start, Next, Offset] | periods(tl(Rows), End)].

next(Cron, At, #{periods := Periods}) -> next_period(local_calendar(Cron), At, Periods).
next_period(_, _, []) -> null;
next_period(Cron, At, [[_, End, _] | Rest]) when At >= End -> next_period(Cron, At, Rest);
next_period(Cron, At, [[Start, End, Offset] | Rest]) ->
    case loom_cron:next(Cron, max(Start, At) + Offset) of
        Local when is_integer(Local), Local - Offset < End -> Local - Offset;
        _ -> next_period(Cron, At, Rest)
    end.

%% Partition UTC, then count calendar slots in constant-offset local ranges.
%% Gaps have no range; folds have two ranges, hence two distinct UTC identities.
count(Cron, First, Last, #{periods := Periods}) ->
    lists:foldl(fun([Start, End, Offset], {N, Tail}) ->
        A = max(First, Start), B = min(Last, End - 1),
        case A =< B of
            false -> {N, Tail};
            true ->
                case loom_cron:count(local_calendar(Cron), A + Offset, B + Offset) of
                    {0, _} -> {N, Tail};
                    {Count, Local} -> {N + Count, Local - Offset}
                end
        end
    end, {0, null}, Periods).

database() ->
    case persistent_term:get(?MODULE, undefined) of
        undefined ->
            {ok, Compressed} = file:read_file(filename:join(code:priv_dir(loom_core), "timezones.json.gz")),
            DB = json:decode(zlib:gunzip(Compressed)),
            persistent_term:put(?MODULE, DB), DB;
        DB -> DB
    end.

%% Local time can be on the next date at the end of the UTC horizon.
%% UTC periods still enforce the exact public upper bound.
local_calendar(Cron) -> Cron#{calendar_max => loom_cron:max_time() + 86400000}.
