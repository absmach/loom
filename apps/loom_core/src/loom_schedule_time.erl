%% Fixed UTC intervals, no local wall-clock/DST interpretation or replay storm.
-module(loom_schedule_time).
-export([due/2]).
-define(MAX, 9007199254740991).

due(#{next_due := Next}, Now) when Next > Now -> not_due;
due(#{next_due := First, template := C}, Now) ->
    Interval = maps:get(interval_ms, C),
    Count = (Now - First) div Interval + 1,
    Last = First + (Count - 1) * Interval,
    Skip = maps:get(misfire, C) =:= skip andalso Now - Last > maps:get(misfire_grace_ms, C),
    #{first_due_unix_ms => First, scheduled_for_unix_ms => Last,
      missed_count => case Skip of true -> Count; false -> Count - 1 end,
      status => case Skip of true -> skipped; false -> pending end,
      next_due => case Last + Interval > ?MAX of true -> null; false -> Last + Interval end}.
