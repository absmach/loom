%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Current accounting for an authorized creation cohort, including superseded
%% attempts. This is not a receipt-time ledger or instance budget headroom.
-module(loom_usage_view).
-include_lib("loom_store/include/loom_store.hrl").
-export([project/5]).

project(Projects, Candidates, Options, Context, Query) ->
    Store = loom_services:store(Options), Ids = [P#project.id || P <- Projects],
    Snapshot = loom_store:read_transaction(Store, fun() ->
        case loom_store:workflow_query_executions(Store, Ids, maps:get(attempt_scan_limit, Query, 10000)) of
            {ok, Attempts} ->
                case unchanged(Store, Candidates, Context, Query) andalso
                        loom_store:workflow_scope_matches(Store, maps:get(scope, Context), Ids) of
                    true -> {ok, Attempts, loom_clock:now_ms()};
                    false -> {error, cohort_changed}
                end;
            Error -> Error
        end
    end),
    case Snapshot of
        {ok, Attempts, AsOf} ->
            Aggregate = project_attempts(Attempts, AsOf),
            case {maps:get(status, Aggregate), maps:get(include_contributors, Query, false)} of
                {available, true} ->
                    Steps = maps:from_list([{{P#project.id, Task}, Step} || P <- Projects,
                        {Step, Task} <- maps:to_list(maps:get(task_ids, loom_workflow:metadata(P)))]),
                    Rows = [#{workflow_id => E#execution.project_id,
                        step_id => maps:get({E#execution.project_id, E#execution.task_id}, Steps),
                        attempt_id => E#execution.id, number => E#execution.attempt,
                        status => E#execution.status, budget => loom_budget:projection(E)} || E <- Attempts],
                    Binding = {maps:get(instance_id, Options), Context,
                        maps:with([created_from_unix_ms, created_before_unix_ms, search, status], Query)},
                    loom_contributors:page(Rows, Binding, Query, Aggregate, true);
                _ -> Aggregate
            end;
        {error, Reason} -> #{status => Reason}
    end.

%% Selection and amounts must describe the same database observation. Host policy
%% was checked outside this transaction; re-read the bounded candidate revisions.
unchanged(Store, Candidates, Context, Query) ->
    case loom_store:workflow_query_range(Store, maps:get(scope, Context),
            maps:get(created_from_unix_ms, Query, 0), maps:get(created_before_unix_ms, Query, 9007199254740991),
            maps:get(scan_limit, Query, 10000)) of
        {ok, Current} -> revisions(Current) =:= revisions(Candidates);
        _ -> false
    end.
revisions(Projects) -> lists:sort([{P#project.id, maps:get(revision, loom_workflow:metadata(P))} || P <- Projects]).

project_attempts(Attempts, AsOf) ->
    Initial = #{verified_count => 0, reserved_count => 0, unaccounted_count => 0,
        released_count => 0, denied_count => 0, overrun_count => 0,
        corrected_count => 0, correction_count => 0,
        verified_usage_microunits => 0, reserved_microunits => 0},
    Counts = lists:foldl(fun count/2, Initial, Attempts),
    Used = maps:get(verified_usage_microunits, Counts),
    Reserved = maps:get(reserved_microunits, Counts),
    case Used =< 9007199254740991 andalso Reserved =< 9007199254740991 of
        false -> #{status => amount_limit_exceeded};
        true ->
            Complete = maps:get(reserved_count, Counts) + maps:get(unaccounted_count, Counts) =:= 0,
            Counts#{status => available, as_of_unix_ms => AsOf, total_attempts => length(Attempts),
                complete => Complete, time_basis => workflow_created_at,
                verified_usage_microunits => case maps:get(verified_count, Counts) of 0 -> null; _ -> Used end,
                total_usage_microunits => case Complete of true -> Used; false -> null end}
    end.

count(E, Counts) ->
    B = loom_budget:projection(E),
    case maps:get(status, B) of
        not_configured -> increment(unaccounted_count, Counts);
        denied -> increment(denied_count, Counts);
        released -> increment(released_count, Counts);
        reserved -> add(reserved_microunits, maps:get(reserved_microunits, B), increment(reserved_count, Counts));
        Status ->
            C1 = add(verified_usage_microunits, maps:get(usage_microunits, B), increment(verified_count, Counts)),
            C2 = case Status of overrun -> increment(overrun_count, C1); _ -> C1 end,
            Corrections = maps:get(correction_count, B),
            case Corrections of
                0 -> C2;
                _ -> add(correction_count, Corrections, increment(corrected_count, C2))
            end
    end.

increment(Key, Counts) -> add(Key, 1, Counts).
add(Key, N, Counts) -> maps:update_with(Key, fun(Value) -> Value + N end, Counts).
