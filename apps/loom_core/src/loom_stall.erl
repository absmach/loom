%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Stalled-run notifications (`run_stalled`): a run that waits for an approval, a
%% signal or message, or stays active, longer than the host's thresholds.
%%
%%   notification: #{types => [run_stalled, ...],
%%                   stalled => #{approval_ms => 3600000, signal_ms => 86400000,
%%                                run_ms => 7200000, check_ms => 60000}}
%%
%% The delivery owner checks active runs every `check_ms` (default one minute) and
%% records one notification per occurrence: per gate wait, per signal or message
%% wait, and once per run for its total duration. The notification ID is derived
%% from when the occurrence began, so later checks of the same stall record
%% nothing new, and a run that resumes and stalls again alerts again. Recording a
%% stall never changes the run.
-module(loom_stall).
-include_lib("loom_store/include/loom_store.hrl").
-export([valid/1, check/1, signal_since/5]).

-define(MIN_MS, 1000).

valid(S) when is_map(S) ->
    lists:all(fun(K) -> lists:member(K, [approval_ms, signal_ms, run_ms, check_ms]) end, maps:keys(S))
        andalso map_size(maps:without([check_ms], S)) > 0
        andalso lists:all(fun(V) -> is_integer(V) andalso V >= ?MIN_MS andalso V =< 31536000000 end, maps:values(S));
valid(_) -> false.

%% When each step started waiting for a signal or message: #{TaskId => {At, Revision}},
%% kept only while it waits (no history, so message loops do not grow the run).
%% A save while the step still waits keeps its start; the entry goes when it stops.
signal_since(Previous, Next, Statuses, Now, Revision) ->
    Since = maps:get(signal_waits_since, Previous, #{}),
    Current = maps:from_list([{Task, maps:get(Task, Since, {Now, Revision})}
        || {Task, waiting_signal} <- maps:to_list(Statuses)]),
    case map_size(Current) of
        0 -> maps:remove(signal_waits_since, Next);
        _ -> Next#{signal_waits_since => Current}
    end.

%% One check over active runs; returns how many stalls were newly recorded.
check(#{stalled := Thresholds, project_options := Instance} = Options) ->
    Store = loom_services:store(Options),
    Now = loom_clock:now_ms(),
    Active = loom_store:list_by(Store, projects, fun(P) -> P#project.status =:= active end),
    Found = lists:append([stalls(P, Thresholds, Now) || P <- Active]),
    length([ok || {P, Reason, Task, Since, Revision, Threshold} <- Found,
        record(Store, P, Reason, Task, Since, Revision, Threshold, Instance)]);
check(_) -> 0.

stalls(P, Thresholds, Now) ->
    W = loom_workflow:metadata(P),
    Over = fun(Key, Since) ->
        case maps:find(Key, Thresholds) of
            {ok, Limit} -> is_integer(Since) andalso Now - Since >= Limit;
            error -> false
        end
    end,
    Statuses = maps:get(statuses, W, #{}),
    Approvals = [{P, approval, Task, Since, maps:get(entered_revision, Wait), maps:get(approval_ms, Thresholds)}
        || {Task, #{entered_at := Since, exited_at := null} = Wait} <- maps:to_list(maps:get(approval_waits, W, #{})),
           maps:get(Task, Statuses, undefined) =:= waiting_gate, Over(approval_ms, Since)],
    Signals = [{P, signal, Task, Since, Revision, maps:get(signal_ms, Thresholds)}
        || {Task, {Since, Revision}} <- maps:to_list(maps:get(signal_waits_since, W, #{})),
           maps:get(Task, Statuses, undefined) =:= waiting_signal, Over(signal_ms, Since)],
    Created = maps:get(created_at, W),
    Run = case Over(run_ms, Created) of
        true -> [{P, run, undefined, Created, 0, maps:get(run_ms, Thresholds)}];
        false -> []
    end,
    Approvals ++ Signals ++ Run.

%% Idempotent: the ID comes from the occurrence, so an existing record is kept.
record(Store, P, Reason, Task, Since, Revision, Threshold, Instance) ->
    N0 = loom_notify:record(P, run_stalled, Task, {Reason, Revision}, Instance),
    Current = maps:get(revision, loom_workflow:metadata(P)),
    Content = (N0#notification.content)#{workflow_revision => Current,
        stall => #{reason => Reason, since_unix_ms => Since, threshold_ms => Threshold}},
    N = N0#notification{content = Content},
    loom_store:transaction(Store, fun() ->
        case loom_store:get(Store, notifications, N#notification.id) of
            {ok, _} -> false;
            _ -> ok = loom_store:put(Store, notifications, N), true
        end
    end).
