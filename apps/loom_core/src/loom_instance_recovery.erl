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
        ok -> ok = loom_schedule:initialize(Options),
            ok = loom_project_sup_sup:reconcile_from_store(Manager, Options);
        _ -> ok
    end,
    erlang:send_after(1000, self(), retry_schedules),
    {noreply, State}.
handle_call({Action, Context, Command}, _, {Registry, Options} = State)
        when Action =:= create_schedule; Action =:= set_schedule; Action =:= trigger_schedule ->
    {reply, loom_schedule:command(Action, Registry, Options, Context, Command), State};
handle_call({Action, Context, Command}, _, {_, Options} = State) when Action =:= schedule_retry; Action =:= cancel_retry ->
    {reply, loom_retry_schedule:command(Action, Options, Context, Command), State};
handle_call({retry, Context, Command}, _, {Registry, Options} = State) ->
    {reply, loom_continuation:retry(Registry, Options, Context, Command), State};
handle_call({resume, Context, Command}, _, {Registry, Options} = State) ->
    {reply, loom_continuation:resume(Registry, Options, Context, Command), State};
handle_call(ready, _, State) -> {reply, ok, State};
handle_call(_, _, State) -> {reply, {error, unknown_call}, State}.
handle_cast(_, State) -> {noreply, State}.

handle_info(retry_schedules, {Registry, Options} = State) ->
    case loom_recovery:check(Options,execute) of
        ok -> loom_retry_schedule:run_due(Registry, Options),loom_schedule:run_due(Registry, Options),
            loom_definition_pause:release_due(Registry, Options);
        _ -> ok
    end,
    erlang:send_after(1000, self(), retry_schedules),
    {noreply, State};
handle_info(_, State) -> {noreply, State}.
