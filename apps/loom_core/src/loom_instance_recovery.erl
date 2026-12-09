%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Reconcile after the instance's services have started, including after a
%% one_for_all restart. Recovery never initializes or clears the shared store.
-module(loom_instance_recovery).
-behaviour(gen_server).
-export([start_link/2, init/1, handle_continue/2, handle_call/3, handle_cast/2, handle_info/2]).

start_link(Registry, Options) -> gen_server:start_link(?MODULE, {Registry, Options}, []).
init(State) -> {ok, State, {continue, recover}}.
handle_continue(recover, {Registry, Options} = State) ->
    Manager = loom_services:resolve({loom_service, Registry, loom_project_sup_sup}),
    case loom_recovery:check(Options,execute) of
        ok -> recover(fun() -> ok = loom_schedule:initialize(Options),
            ok = loom_queued_repair:run(Options),
            ok = loom_project_sup_sup:reconcile_from_store(Manager, Options) end, 50);
        _ -> ok
    end,
    erlang:send_after(1000, self(), retry_schedules),
    {noreply, State}.

%% A store momentarily overloaded or unreachable delays recovery rather than
%% crashing it, which would restart the instance and recover all over again.
%% Callers waiting on `ready` wait for it; both steps are safe to repeat.
recover(Fun, Tries) ->
    case loom_api:background(fun() -> Fun(), done end, skipped) of
        done -> ok;
        skipped when Tries > 1 -> timer:sleep(200), recover(Fun, Tries - 1);
        skipped -> Fun()
    end.
handle_call({Action, Context, Command}, _, {Registry, Options} = State)
        when Action =:= create_schedule; Action =:= set_schedule; Action =:= trigger_schedule;
             Action =:= backfill_schedule ->
    {reply, loom_schedule:command(Action, Registry, Options, Context, Command), State};
handle_call({Action, Context, Command}, _, {_, Options} = State) when Action =:= schedule_retry; Action =:= cancel_retry ->
    {reply, loom_retry_schedule:command(Action, Options, Context, Command), State};
handle_call({retry, Context, Command}, _, {Registry, Options} = State) ->
    {reply, loom_continuation:retry(Registry, Options, Context, Command), State};
handle_call({resume, Context, Command}, _, {Registry, Options} = State) ->
    {reply, loom_continuation:resume(Registry, Options, Context, Command), State};
handle_call({deployment, Type, Context, Command}, _, {_, Options} = State) ->
    {reply, loom_deployment:command(Type, Options, Context, Command), State};
handle_call(ready, _, State) -> {reply, ok, State};
handle_call(_, _, State) -> {reply, {error, unknown_call}, State}.
%% A flow-controlled run finished: release its key's queue now. Coalesce a burst.
handle_cast(flow_kick, {Registry, Options} = State) ->
    flush(flow_kick),
    case loom_recovery:check(Options, execute) of
        ok -> loom_api:background(fun() -> flow(Registry, Options) end, skipped);
        _ -> ok
    end,
    {noreply, State};
%% A publish opened a batch due at At.
handle_cast({batch_due, At}, State) ->
    batch_timer(At),
    {noreply, State};
handle_cast(_, State) -> {noreply, State}.

flush(Message) ->
    receive {'$gen_cast', Message} -> flush(Message) after 0 -> ok end.

handle_info(retry_schedules, {Registry, Options} = State) ->
    ok = loom_deployment:refresh(Options),
    case loom_recovery:check(Options,execute) of
        ok ->
            %% Each is guarded on its own: one the store sheds waits for the
            %% next tick without holding up the others.
            [loom_api:background(fun() -> Due(Registry, Options) end, skipped) || Due <- [
                fun loom_run_keeper:check/2,
                fun loom_retry_schedule:run_due/2, fun loom_schedule:run_due/2,
                fun loom_delay:release_due/2, fun loom_definition_pause:release_due/2,
                fun batches/2, fun flow/2, fun loom_event_wait:redeliver/2]];
        _ -> ok
    end,
    erlang:send_after(1000, self(), retry_schedules),
    {noreply, State};
handle_info(flow_due, {Registry, Options} = State) ->
    erlang:erase(flow_timer),
    case loom_recovery:check(Options, execute) of
        ok -> loom_api:background(fun() -> flow(Registry, Options) end, skipped);
        _ -> ok
    end,
    {noreply, State};
handle_info(batch_due, {Registry, Options} = State) ->
    erlang:erase(batch_timer),
    case loom_recovery:check(Options, execute) of
        ok -> loom_api:background(fun() -> batches(Registry, Options) end, skipped);
        _ -> ok
    end,
    {noreply, State};
handle_info(_, State) -> {noreply, State}.

%% Flush event batches, then wake when the next open one is due if that is
%% sooner than the next tick.
batches(Registry, Options) ->
    case loom_event_batch:flush_due(Registry, Options) of
        none -> ok;
        At -> batch_timer(At)
    end.

%% One timer, at the earliest due time asked for.
batch_timer(At) ->
    case erlang:get(batch_timer) of
        {_, Armed} when Armed =< At -> ok;
        Previous ->
            case Previous of
                {Old, _} -> loom_clock:cancel(Old);
                undefined -> ok
            end,
            erlang:put(batch_timer, {loom_clock:send_at(At, self(), batch_due), At})
    end.

%% Release flow queues, then wake when the next debounce wait or rate window
%% ends if that is sooner than the next tick. One timer at a time.
flow(Registry, Options) ->
    case loom_flow:release_due(Registry, Options) of
        none -> ok;
        At ->
            case erlang:get(flow_timer) of
                undefined -> ok;
                Old -> loom_clock:cancel(Old)
            end,
            erlang:put(flow_timer, loom_clock:send_at(At, self(), flow_due))
    end.
