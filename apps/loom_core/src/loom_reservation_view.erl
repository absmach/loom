%% Read-only capacity evidence for a previously authorized workflow cohort.
%% Attempts remain the source of truth; this projection never changes admission.
-module(loom_reservation_view).
-include_lib("loom_store/include/loom_store.hrl").
-export([project/5]).

project(Projects, Options, Context, Query, CanSeeLimit) ->
    Store = loom_services:store(Options), Ids = [P#project.id || P <- Projects],
    Snapshot = loom_store:read_transaction(Store, fun() ->
        case loom_store:workflow_executions(Store, Ids, maps:get(attempt_scan_limit, Query, 10000)) of
            {ok, Attempts} ->
                %% Recheck ownership with the attempts. Filter membership
                %% belongs to the earlier workflow snapshot.
                case lists:all(fun(Id) ->
                    case loom_workflow:lookup(Options, Context, Id) of {ok, _} -> true; _ -> false end
                end, Ids) of
                    true ->
                        Limit = case CanSeeLimit of true -> loom_outstanding_control:limit(Options); false -> infinity end,
                        {ok, Attempts, Limit, erlang:system_time(millisecond)};
                    false -> {error, cohort_changed}
                end;
            Error -> Error
        end
    end),
    case Snapshot of
        {ok, Attempts, Limit, AsOf} ->
            Counts = lists:foldl(fun count/2, #{held => 0, released => 0, denied => 0,
                held_by_state => #{queued => 0, running => 0, uncertain => 0}}, Attempts),
            Kind = case {CanSeeLimit, Limit} of
                {false, _} -> hidden; {true, infinity} -> unlimited; _ -> finite
            end,
            Counts#{status => available, as_of_unix_ms => AsOf, total_attempts => length(Attempts),
                limit_kind => Kind, max_outstanding => case Kind of finite -> Limit; _ -> null end};
        {error, Reason} -> #{status => Reason}
    end.

count(E, Counts) ->
    Status = maps:get(status, loom_operation_capacity:projection(E)),
    Next = maps:update_with(Status, fun(N) -> N + 1 end, Counts),
    case Status of
        held -> Next#{held_by_state => maps:update_with(E#execution.status,
            fun(N) -> N + 1 end, maps:get(held_by_state, Next))};
        _ -> Next
    end.
