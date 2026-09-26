%% Durable latest waits, bounded by definition steps. Boundaries observe engine
%% state transitions; they do not reconstruct events or infer causality.
-module(loom_wait_timing).
-export([advance/6, projection/3]).

advance(Previous, Next, Statuses, Now, Revision, Kind) ->
    {Key, _, Waiting} = contract(Kind),
    Before = maps:get(statuses, Previous, #{}),
    Recorded = maps:get(Key, Previous, #{}),
    Waits = lists:foldl(fun(S, Acc) ->
        Id = maps:get(maps:get(id, S), maps:get(task_ids, Next)),
        Old = maps:get(Id, Before, undefined), New = maps:get(Id, Statuses, undefined),
        case {Old, New} of
            {Waiting, Waiting} -> Acc;
            {_, Waiting} ->
                N = maps:get(count, maps:get(Id, Acc, #{}), 0) + 1,
                Acc#{Id => #{count => N, entered_at => Now, entered_revision => Revision,
                    exited_at => null, exited_revision => null, exit_status => null}};
            {Waiting, Status} when Status =/= undefined ->
                Wait = maps:get(Id, Acc, #{count => 1, entered_at => null, entered_revision => null}),
                Acc#{Id => Wait#{exited_at => Now, exited_revision => Revision, exit_status => Status}};
            _ -> Acc
        end
    end, Recorded, [S || S <- maps:get(steps, maps:get(definition, Next)), eligible(Kind, S)]),
    case map_size(Waits) of
        0 -> Next;
        _ -> Next#{Key => Waits}
    end.

projection(W, Task, Kind) ->
    {Key, Version, _} = contract(Kind),
    Unknown = maps:get(Version, W, undefined) =/= 1,
    case maps:find(Task, maps:get(Key, W, #{})) of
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

contract(approval) -> {approval_waits, approval_timing_version, waiting_gate};
contract(dependency) -> {dependency_waits, dependency_timing_version, waiting_dependencies}.
eligible(approval, S) -> maps:get(kind, S) =:= gate;
eligible(dependency, S) -> maps:get(dependencies, S, []) =/= [].
