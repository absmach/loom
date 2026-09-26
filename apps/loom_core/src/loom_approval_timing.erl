%% Durable engine boundaries for the latest approval wait per gate. This bounded
%% projection never reconstructs timings from events or changes gate authority.
-module(loom_approval_timing).
-export([advance/5, projection/2]).

advance(Previous, Next, Statuses, Now, Revision) ->
    Before = maps:get(statuses, Previous, #{}),
    Recorded = maps:get(approval_waits, Previous, #{}),
    Waits = lists:foldl(fun(S, Acc) ->
        Id = maps:get(maps:get(id, S), maps:get(task_ids, Next)),
        Old = maps:get(Id, Before, undefined), New = maps:get(Id, Statuses, undefined),
        case {Old, New} of
            {waiting_gate, waiting_gate} -> Acc;
            {_, waiting_gate} ->
                N = maps:get(count, maps:get(Id, Acc, #{}), 0) + 1,
                Acc#{Id => #{count => N, entered_at => Now, entered_revision => Revision,
                    exited_at => null, exited_revision => null, exit_status => null}};
            {waiting_gate, Status} when Status =/= undefined ->
                Wait = maps:get(Id, Acc, #{count => 1, entered_at => null, entered_revision => null}),
                Acc#{Id => Wait#{exited_at => Now, exited_revision => Revision, exit_status => Status}};
            _ -> Acc
        end
    end, Recorded, [S || S = #{kind := gate} <- maps:get(steps, maps:get(definition, Next))]),
    case map_size(Waits) of
        0 -> Next;
        _ -> Next#{approval_waits => Waits}
    end.

projection(W, Task) ->
    Unknown = maps:get(approval_timing_version, W, undefined) =/= 1,
    case maps:find(Task, maps:get(approval_waits, W, #{})) of
        error -> #{state => not_recorded, started_at_unix_ms => null, finished_at_unix_ms => null,
            start_revision => null, finish_revision => null, duration_ms => null,
            exit_status => null, occurrence => null, omitted_occurrences => 0, earlier_history_unknown => Unknown};
        {ok, #{count := Count, entered_at := Start, exited_at := Finish} = Wait} ->
            Duration = case is_integer(Start) andalso is_integer(Finish) andalso Finish >= Start of
                true -> Finish - Start;
                false -> null
            end,
            #{state => case Finish of null -> open; _ -> closed end,
                started_at_unix_ms => Start, finished_at_unix_ms => Finish, duration_ms => Duration,
                start_revision => maps:get(entered_revision, Wait), finish_revision => maps:get(exited_revision, Wait),
                exit_status => maps:get(exit_status, Wait), occurrence => Count,
                omitted_occurrences => Count - 1, earlier_history_unknown => Unknown}
    end.
