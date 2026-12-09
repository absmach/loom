%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Authorized cohort projection. Durable step states and ephemeral local leases
%% have separate observation times; neither proves remote executor health.
-module(loom_execution_view).
-include_lib("loom_store/include/loom_store.hrl").
-export([project/5]).

project(Projects, Options, Context, Query, AsOf) ->
    Size = lists:sum([length(maps:get(steps, maps:get(definition, loom_workflow:metadata(P)))) || P <- Projects]),
    case Size =< maps:get(execution_scan_limit, Query, 10000) of
        false -> #{status => query_limit_exceeded};
        true -> project_bounded(Projects, Options, Context, Query, AsOf)
    end.

project_bounded(Projects, Options, Context, Query, AsOf) ->
    {Tasks, Counts, Gates} = lists:foldl(fun steps/2, {#{}, #{}, 0}, Projects),
    case map_size(Counts) =< 256 of
        false -> #{status => query_limit_exceeded};
        true ->
            View = project_runtime(Projects, Tasks, Counts, Gates, Options, Context, Query, AsOf),
            case iolist_size(json:encode(View)) =< 262144 of
                true -> View;
                false -> #{status => query_limit_exceeded}
            end
    end.

project_runtime(Projects, Tasks, Counts, Gates, Options, Context, Query, AsOf) ->
    %% Host callbacks and service calls stay outside storage transactions.
    CanSeeLimit = ok =:= loom_authorization:check(Options, observe_capacity, Context,
        #{instance_id => maps:get(instance_id, Options)}),
    Reservations = loom_reservation_view:project(Projects, Options, Context, Query, CanSeeLimit),
    Runtime = try loom_services:capacity_call(maps:get(capacity_manager, Options), observe, [Tasks])
        catch exit:_ -> #{status => unavailable} end,
    Available = maps:get(status, Runtime) =:= available,
    Operations = [#{operation => Name, operation_version => Version, by_status => States,
        active_local => value(Available, maps:get(active, Runtime, #{}), Key),
        queued_local => value(Available, maps:get(queued, Runtime, #{}), Key)}
        || {Key = {Name, Version}, States} <- lists:sort(maps:to_list(Counts))],
    Local = #{status => maps:get(status, Runtime),
        as_of_unix_ms => maps:get(as_of_unix_ms, Runtime, null),
        active => total(Available, maps:get(active, Runtime, #{})),
        queued => total(Available, maps:get(queued, Runtime, #{})),
        max_workers => case CanSeeLimit andalso Available of true -> maps:get(max_workers, Runtime); false -> null end,
        limit_visible => CanSeeLimit},
    #{status => available, as_of_unix_ms => AsOf, local => Local, operations => Operations,
        waiting_gates => Gates, remote_health => unknown, outstanding_reservations => Reservations}.

steps(P, Acc) ->
    W = loom_workflow:metadata(P), Ids = maps:get(task_ids, W), Statuses = maps:get(statuses, W),
    lists:foldl(fun(S, {Tasks, Counts, Gates}) ->
        Task = maps:get(maps:get(id, S), Ids), Status = maps:get(Task, Statuses, unknown),
        case maps:get(kind, S) of
            gate -> {Tasks, Counts, Gates + case Status of waiting_gate -> 1; _ -> 0 end};
            operation ->
                Key = {maps:get(operation, S), maps:get(operation_version, S)},
                Known = [waiting_dependencies, ready, retry_waiting, running, completed, skipped, failed, cancelled, uncertain],
                State = case lists:member(Status, Known) of true -> Status; false -> unknown end,
                Initial = maps:from_list([{K, 0} || K <- [unknown | Known]]),
                Next = maps:update_with(State, fun(N) -> N + 1 end, maps:get(Key, Counts, Initial)),
                {Tasks#{{P#project.id, Task} => Key}, Counts#{Key => Next}, Gates};
            %% Waits, sleeps, children and loops have no operation capacity row.
            _ -> {Tasks, Counts, Gates}
        end
    end, Acc, maps:get(steps, maps:get(definition, W))).

value(true, Counts, Key) -> maps:get(Key, Counts, 0);
value(false, _, _) -> null.
total(true, Counts) -> lists:sum(maps:values(Counts));
total(false, _) -> null.
