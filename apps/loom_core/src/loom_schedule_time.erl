%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Zoned cron, fixed intervals and one-off instants, with bounded missed-slot coalescing.
-module(loom_schedule_time).
-export([due/2, first/1, rules/1, slots/4]).
-define(MAX, 9007199254740991).

first(#{cron := Expression, start_at_unix_ms := Start} = Template) ->
    {ok, C} = loom_cron:parse(Expression), loom_timezone:next(C, Start, rules(Template));
first(#{start_at_unix_ms := Start}) -> Start.

due(#{next_due := Next}, Now) when Next > Now -> not_due;
due(#{next_due := First, template := #{cron := Expression} = C} = S, Now) ->
    {ok, Cron} = loom_cron:parse(Expression),
    Rules = case maps:find(timezone_rules, S) of
        {ok, Saved} -> Saved;
        error ->
            %% Only pre-timezone UTC records may lack a retained ruleset.
            <<"UTC">> = maps:get(timezone, C, <<"UTC">>), rules(C)
    end,
    {Count, Last} = loom_timezone:count(Cron, First, Now, Rules),
    Skip = maps:get(misfire, C) =:= skip andalso Now - Last > maps:get(misfire_grace_ms, C),
    #{first_due_unix_ms => First, scheduled_for_unix_ms => Last,
      missed_count => case Skip of true -> Count; false -> Count - 1 end,
      status => case Skip of true -> skipped; false -> pending end,
      next_due => loom_timezone:next(Cron, Last + 1, Rules)};
%% A one-off schedule has a single slot at start_at_unix_ms. Firing it leaves no
%% next slot, so the owner disables the schedule; a late run follows misfire.
due(#{next_due := First, template := #{once := true} = C}, Now) ->
    Skip = maps:get(misfire, C) =:= skip andalso Now - First > maps:get(misfire_grace_ms, C),
    #{first_due_unix_ms => First, scheduled_for_unix_ms => First,
      missed_count => case Skip of true -> 1; false -> 0 end,
      status => case Skip of true -> skipped; false -> pending end,
      next_due => null};
due(#{next_due := First, template := C}, Now) ->
    Interval = maps:get(interval_ms, C),
    Count = (Now - First) div Interval + 1,
    Last = First + (Count - 1) * Interval,
    Skip = maps:get(misfire, C) =:= skip andalso Now - Last > maps:get(misfire_grace_ms, C),
    #{first_due_unix_ms => First, scheduled_for_unix_ms => Last,
      missed_count => case Skip of true -> Count; false -> Count - 1 end,
      status => case Skip of true -> skipped; false -> pending end,
      next_due => case Last + Interval > ?MAX of true -> null; false -> Last + Interval end}.

%% The schedule's slots in [From, Until), oldest first: {ok, Slots}, or
%% too_many when there are more than Max.
slots(#{template := #{once := true, start_at_unix_ms := At}}, From, Until, _) ->
    {ok, [At || At >= From, At < Until]};
slots(#{template := #{cron := Expression} = C} = S, From, Until, Max) ->
    {ok, Cron} = loom_cron:parse(Expression),
    Rules = maps:get(timezone_rules, S, rules(C)),
    Start = max(From, maps:get(start_at_unix_ms, C)),
    cron_slots(Cron, Rules, loom_timezone:next(Cron, Start, Rules), Until, Max, []);
slots(#{template := #{interval_ms := Interval, start_at_unix_ms := Start}}, From, Until, Max) ->
    K = case From > Start of true -> (From - Start + Interval - 1) div Interval; false -> 0 end,
    First = Start + K * Interval,
    Count = case First < Until of true -> (Until - 1 - First) div Interval + 1; false -> 0 end,
    case Count > Max of
        true -> too_many;
        false -> {ok, [First + N * Interval || N <- lists:seq(0, Count - 1)]}
    end.

cron_slots(_, _, T, Until, _, Acc) when not is_integer(T); T >= Until -> {ok, lists:reverse(Acc)};
cron_slots(_, _, _, _, Max, Acc) when length(Acc) >= Max -> too_many;
cron_slots(Cron, Rules, T, Until, Max, Acc) ->
    cron_slots(Cron, Rules, loom_timezone:next(Cron, T + 1, Rules), Until, Max, [T | Acc]).

rules(Template) ->
    {ok, Rules} = loom_timezone:rules(maps:get(timezone, Template, <<"UTC">>)), Rules.
