%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Durable wait occurrences, bounded per kind and definition step. Boundaries observe engine
%% state transitions; they do not reconstruct events or infer causality.
-module(loom_wait_timing).
-export([advance/6, projection/3, history/3, coverage/3, bind_attempt/3, retain/1]).
-define(RETAINED_WAITS, 64).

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
                Prior = maps:get(Id, Acc, #{}),
                N = maps:get(count, Prior, 0) + 1,
                History = case map_size(Prior) of
                    0 -> [];
                    _ -> lists:sublist([maps:remove(history, Prior) | maps:get(history, Prior, [])], ?RETAINED_WAITS - 1)
                end,
                Acc#{Id => #{count => N, entered_at => Now, entered_revision => Revision,
                    exited_at => null, exited_revision => null, exit_status => null,
                    history => History, linkable => true, attempt_id => null}};
            {Waiting, Status} when Status =/= undefined ->
                Wait = maps:get(Id, Acc, #{count => 1, entered_at => null, entered_revision => null}),
                Acc#{Id => Wait#{exited_at => Now, exited_revision => Revision, exit_status => Status}};
            {ready, Status} when Status =/= ready, Kind =:= dependency ->
                case maps:find(Id, Acc) of
                    {ok, Wait} -> Acc#{Id => Wait#{linkable => false}};
                    error -> Acc
                end;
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

%% Admission binds a newly recorded readiness occurrence exactly once, in the
%% execution-intent commit. Legacy data and subsequent retries are never guessed.
bind_attempt(W, Task, Attempt) ->
    Waits = maps:get(dependency_waits, W, #{}),
    case maps:find(Task, Waits) of
        {ok, #{linkable := true, exit_status := ready} = Wait} ->
            W#{dependency_waits => Waits#{Task => Wait#{attempt_id => Attempt, linkable => false}}};
        _ -> W
    end.

history(W, Task, Kind) ->
    {Key, Version, _} = contract(Kind),
    Unknown = maps:get(Version, W, undefined) =/= 1,
    [occurrence(Task, Kind, Wait, Unknown) || Wait <- retained(W, Task, Key)].

retained(W, Task, Key) ->
    case maps:find(Task, maps:get(Key, W, #{})) of
        error -> [];
        {ok, Wait} -> lists:reverse([maps:remove(history, Wait) | maps:get(history, Wait, [])])
    end.

coverage(W, Task, Kind) ->
    {Key, Version, _} = contract(Kind),
    Wait = maps:get(Task, maps:get(Key, W, #{}), #{}),
    Count = maps:get(count, Wait, 0), Retained = length(retained(W, Task, Key)),
    #{retained_count => Retained, occurrence_count => Count,
        omitted_occurrences => Count - Retained,
        earlier_history_unknown => maps:get(Version, W, undefined) =/= 1,
        retention_limit => ?RETAINED_WAITS, workflow_archive_limit => 256}.

occurrence(Task, Kind, Wait, Unknown) ->
    {Key, Version, _} = contract(Kind),
    Base = projection(#{Key => #{Task => Wait}, Version => case Unknown of true -> 0; false -> 1 end}, Task, Kind),
    Count = maps:get(count, Wait),
    Base#{wait_id => <<Task/binary, ":", (atom_to_binary(Kind))/binary, ":", (integer_to_binary(Count))/binary>>,
        kind => Kind, attempt_id => maps:get(attempt_id, Wait, null), omitted_occurrences => 0}.

%% The project record is a bounded durable envelope. Preserve each current wait,
%% but cap archived occurrences across the workflow as well as per step/kind.
retain(W) ->
    Keys = [dependency_waits, approval_waits],
    Older = [{revision_key(H), Key, Task, maps:get(count, H)} ||
        Key <- Keys, {Task, Wait} <- maps:to_list(maps:get(Key, W, #{})), H <- maps:get(history, Wait, [])],
    case length(Older) > 256 of
        false -> W;
        true ->
            Keep = maps:from_list([{Identity, true} || Identity <- lists:sublist(lists:reverse(lists:sort(Older)), 256)]),
            lists:foldl(fun(Key, Acc) ->
                case maps:find(Key, Acc) of
                    error -> Acc;
                    {ok, Waits} -> Acc#{Key => maps:map(fun(Task, Wait) ->
                        Wait#{history => [H || H <- maps:get(history, Wait, []),
                            maps:is_key({revision_key(H), Key, Task, maps:get(count, H)}, Keep)]}
                    end, Waits)}
                end
            end, W, Keys)
    end.

revision_key(H) -> case maps:get(entered_revision, H, null) of N when is_integer(N) -> N; _ -> -1 end.
