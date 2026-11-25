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
-export([start_link/1, init/1, handle_call/3, handle_cast/2, handle_info/2]).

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
        Active = [P#project.id || P <- loom_store:list_by(Store, projects, fun(P) -> P#project.status =:= active end)],
        Active =/= []
            andalso loom_store:list_by(Store, executions, fun(E) -> lists:member(E#execution.status, [queued, running]) end) =:= []
            andalso lists:all(fun(Id) -> timed(loom_store:workflow_records(Store, tasks, Id)) end, Active)
    catch _:_ -> false
    end.

%% A run waiting on time alone: some step sleeps or backs off, and none is ready,
%% running or waiting on anything else.
timed(Tasks) ->
    Statuses = [T#task.status || T <- Tasks],
    lists:any(fun(S) -> S =:= sleeping orelse S =:= retry_waiting end, Statuses)
        andalso not lists:any(fun(S) -> lists:member(S, [ready, running, waiting_signal, waiting_gate,
            waiting_children, waiting_child, queued]) end, Statuses).
