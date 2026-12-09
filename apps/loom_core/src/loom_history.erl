%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Current terminal outcomes grouped by finish time, not by creation cohort.
%% This is a projection of retained workflow state, not an immutable event log.
-module(loom_history).
-include_lib("loom_store/include/loom_store.hrl").
-export([statuses/1, summary/1, project/3]).

statuses(Query) ->
    All = [completed, failed, rejected, cancelled],
    case maps:find(status, Query) of
        error -> All;
        {ok, Status} -> [S || S <- All, S =:= Status]
    end.

summary(P) ->
    W = loom_workflow:metadata(P),
    #{workflow_id => P#project.id, status => P#project.status,
        name => maps:get(name, maps:get(definition, W)),
        host_run_id => maps:get(host_run_id, maps:get(submission, W)),
        created_at_unix_ms => maps:get(created_at, W, null),
        finished_at_unix_ms => maps:get(finished_at, W, null)}.

project(Summaries, Query, AsOf) ->
    From = maps:get(from_unix_ms, Query), Before = maps:get(before_unix_ms, Query),
    Width = maps:get(bucket_ms, Query),
    {Placed, Unplaced} = lists:partition(fun(S) -> valid_time(maps:get(finished_at_unix_ms, S)) end, Summaries),
    Groups = lists:foldl(fun(S, Acc) ->
        Bucket = (maps:get(finished_at_unix_ms, S) - From) div Width,
        maps:update_with(Bucket, fun(Rows) -> [S | Rows] end, [S], Acc)
    end, #{}, Placed),
    Buckets = [begin
        Start = From + N * Width, End = min(Before, Start + Width),
        (stats(maps:get(N, Groups, []), End - Start))#{from_unix_ms => Start, before_unix_ms => End}
    end || N <- lists:seq(0, (Before - From + Width - 1) div Width - 1)],
    #{schema_version => 1, time_basis => finished_at, as_of_unix_ms => AsOf,
        from_unix_ms => From, before_unix_ms => Before, bucket_ms => Width,
        unplaced_terminal_count => length(Unplaced), complete => Unplaced =:= [],
        summary => stats(Placed, Before - From), buckets => Buckets}.

stats(Rows, Width) ->
    Count = length(Rows),
    Outcomes = lists:foldl(fun(S, Acc) -> maps:update_with(maps:get(status, S), fun(N) -> N + 1 end, Acc) end,
        #{completed => 0, failed => 0, rejected => 0, cancelled => 0}, Rows),
    Samples = lists:sort([Finish - Created || S <- Rows,
        Finish <- [maps:get(finished_at_unix_ms, S)], Created <- [maps:get(created_at_unix_ms, S)],
        valid_time(Created), Created =< Finish]),
    Known = length(Samples),
    #{total => Count, by_status => Outcomes, finishes_per_hour => Count * 3600000 / Width,
        failed_share_basis_points => case Count of 0 -> null; _ -> maps:get(failed, Outcomes) * 10000 div Count end,
        duration => #{known_count => Known, unknown_count => Count - Known,
            mean_ms => case Known of 0 -> null; _ -> lists:sum(Samples) div Known end,
            p50_ms => percentile(Samples, Known, 50), p95_ms => percentile(Samples, Known, 95),
            min_ms => case Samples of [] -> null; [First | _] -> First end,
            max_ms => case Samples of [] -> null; _ -> lists:last(Samples) end}}.
percentile([], _, _) -> null;
percentile(Sorted, Count, Percent) -> lists:nth((Count * Percent + 99) div 100, Sorted).
valid_time(N) -> is_integer(N) andalso N >= 0 andalso N =< 9007199254740991.
