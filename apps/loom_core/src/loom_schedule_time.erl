%% UTC cron and fixed intervals, with bounded missed-slot coalescing.
-module(loom_schedule_time).
-export([due/2, first/1]).
-define(MAX, 9007199254740991).

first(#{cron := Expression, start_at_unix_ms := Start}) ->
    {ok, C} = loom_cron:parse(Expression), loom_cron:next(C, Start);
first(#{start_at_unix_ms := Start}) -> Start.

due(#{next_due := Next}, Now) when Next > Now -> not_due;
due(#{next_due := First, template := #{cron := Expression} = C}, Now) ->
    {ok, Cron} = loom_cron:parse(Expression),
    {Count, Last} = loom_cron:count(Cron, First, Now),
    Skip = maps:get(misfire, C) =:= skip andalso Now - Last > maps:get(misfire_grace_ms, C),
    #{first_due_unix_ms => First, scheduled_for_unix_ms => Last,
      missed_count => case Skip of true -> Count; false -> Count - 1 end,
      status => case Skip of true -> skipped; false -> pending end,
      next_due => loom_cron:next(Cron, Last + 1)};
due(#{next_due := First, template := C}, Now) ->
    Interval = maps:get(interval_ms, C),
    Count = (Now - First) div Interval + 1,
    Last = First + (Count - 1) * Interval,
    Skip = maps:get(misfire, C) =:= skip andalso Now - Last > maps:get(misfire_grace_ms, C),
    #{first_due_unix_ms => First, scheduled_for_unix_ms => Last,
      missed_count => case Skip of true -> Count; false -> Count - 1 end,
      status => case Skip of true -> skipped; false -> pending end,
      next_due => case Last + Interval > ?MAX of true -> null; false -> Last + Interval end}.
