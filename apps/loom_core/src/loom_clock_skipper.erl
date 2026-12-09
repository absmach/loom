%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Automatic time skipping for a development instance on virtual time
%% (loom_clock): when every active run is waiting on time alone (a sleep, in a
%% definition or in journaled code, or a retry backoff), with no attempt queued or
%% running and no step ready, for two checks in a row, the clock jumps to the next
%% armed timer, so the sleeps and backoffs pass at once.
%%
%% A run that is settling (its last step just finished), or that waits for a
%% signal, event, approval or child run, stops skipping for every run: time then
%% moves only in real time or by hand (loom_clock:advance/1), so a wait is never
%% timed out behind the developer's back.
-module(loom_clock_skipper).
-behaviour(gen_server).
-include_lib("loom_store/include/loom_store.hrl").
-export([start_link/1, init/1, handle_call/3, handle_cast/2, handle_info/2, waits_on_time/2]).

-define(TICK_MS, 50).

start_link(Instance) -> gen_server:start_link(?MODULE, Instance, []).

init(Instance) ->
    loom_clock:virtual(),
    erlang:send_after(?TICK_MS, self(), tick),
    {ok, #{instance => Instance, idle => 0, skips => 0}}.

handle_call(_, _, S) -> {reply, {error, unknown_call}, S}.
handle_cast(_, S) -> {noreply, S}.

handle_info(tick, S = #{instance := Instance, idle := Idle}) ->
    erlang:send_after(?TICK_MS, self(), tick),
    case idle(Instance) of
        false -> {noreply, S#{idle => 0}};
        true when Idle >= 1 ->
            case loom_clock:skip() of
                {ok, none} -> {noreply, S#{idle => Idle + 1}};
                {ok, _} -> {noreply, S#{idle => 0, skips => maps:get(skips, S) + 1}};
                _ -> {noreply, S}
            end;
        true -> {noreply, S#{idle => Idle + 1}}
    end;
handle_info(_, S) -> {noreply, S}.

idle(Instance) ->
    try
        Store = loom_services:store(loom_instance:options(Instance)),
        Active = loom_store:list_by(Store, projects, fun(P) -> P#project.status =:= active end),
        Active =/= []
            andalso loom_store:list_by(Store, executions, fun(E) -> lists:member(E#execution.status, [queued, running]) end) =:= []
            andalso lists:all(fun(P) -> timed(P, loom_store:workflow_records(Store, tasks, P#project.id)) end, Active)
            andalso lists:all(fun(P) -> armed(Instance, Store, P) end, Active)
    catch _:_ -> false
    end.

%% Whether one active run waits on time alone, with none of its attempts queued
%% or running (a test kit skips time for its own run with this).
waits_on_time(Instance, WorkflowId) ->
    try
        Store = loom_services:store(loom_instance:options(Instance)),
        case loom_store:get(Store, projects, WorkflowId) of
            {ok, P = #project{status = active}} ->
                [] =:= [E || E = #execution{status = S} <- loom_store:workflow_records(Store, executions, WorkflowId),
                    lists:member(S, [queued, running])]
                    andalso timed(P, loom_store:workflow_records(Store, tasks, WorkflowId))
                    andalso armed(Instance, Store, P);
            _ -> false
        end
    catch _:_ -> false
    end.

%% A step commits that it sleeps (the scheduler, that a step is throttled) before
%% it arms the timer. A skip in between would jump past it to the next one armed,
%% often the run's own deadline. Each arms before it answers a call, so a run
%% that still waits on time after these answers has its timers armed.
armed(Instance, Store, #project{id = Id}) ->
    {ok, Sup} = loom_project_sup_sup:project_pid(loom_instance:service(Instance, loom_project_sup_sup), Id),
    Services = supervisor:which_children(Sup),
    {_, Coordinator, _, _} = lists:keyfind(loom_project_coordinator, 1, Services),
    {_, Scheduler, _, _} = lists:keyfind(loom_scheduler, 1, Services),
    _ = [loom_task:get_task(loom_project_coordinator:get_task_pid(Coordinator, T#task.id)) ||
        T <- loom_store:workflow_records(Store, tasks, Id),
        lists:member(T#task.status, [sleeping, retry_waiting])],
    _ = loom_scheduler:status(Scheduler),
    case loom_store:get(Store, projects, Id) of
        {ok, P = #project{status = active}} -> timed(P, loom_store:workflow_records(Store, tasks, Id));
        _ -> false
    end.

%% A run waiting on time alone: some step sleeps, backs off or waits for its rate
%% limits to refill or a circuit breaker to reopen, and none is ready, running or
%% waiting on anything else.
timed(P, Tasks) ->
    W = loom_workflow:metadata(P),
    Throttled = maps:merge(maps:get(rate_waits, W, #{}), maps:get(circuit_waits, W, #{})),
    Statuses = [case T#task.status =:= ready andalso maps:is_key(T#task.id, Throttled) of
        true -> rate_waiting;
        false -> T#task.status
    end || T <- Tasks],
    lists:any(fun(S) -> lists:member(S, [sleeping, retry_waiting, rate_waiting]) end, Statuses)
        andalso not lists:any(fun(S) -> lists:member(S, [ready, running, waiting_signal, waiting_gate,
            waiting_children, waiting_child, queued]) end, Statuses).
