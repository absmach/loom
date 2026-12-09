%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

-module(loom_worker).

-behaviour(gen_server).

-export([start_link/3, status/1, result/1]).
-export([init/1, handle_continue/2, handle_call/3, handle_cast/2, handle_info/2]).

start_link(Adapter, TaskPackage, Options) ->
    gen_server:start_link(?MODULE, {Adapter, TaskPackage, Options}, []).

status(Pid) ->
    gen_server:call(Pid, status).

result(Pid) ->
    gen_server:call(Pid, result).

init({Adapter, TaskPackage, Options}) ->
    {ok, #{
        adapter => Adapter,
        task_package => TaskPackage,
        options => Options,
        status => running,
        result => undefined
    }, {continue, execute}}.

handle_continue(execute, State) ->
    Adapter = maps:get(adapter, State),
    TaskPackage = maps:get(task_package, State),
    Options = maps:get(options, State),
    Result = Adapter:run(TaskPackage, maps:remove(completion_owner, Options)),
    notify_completion(maps:get(completion_owner, Options, undefined), Result),
    {noreply, State#{status => completed, result => Result}}.

notify_completion(undefined, _Result) ->
    ok;
notify_completion(Owner, Result) ->
    Owner ! {worker_completed, self(), Result},
    ok.

handle_call(status, _From, State) ->
    {reply, maps:get(status, State), State};
handle_call(result, _From, #{status := running} = State) ->
    {reply, pending, State};
handle_call(result, _From, State) ->
    {reply, maps:get(result, State), State}.

handle_cast(_Message, State) ->
    {noreply, State}.

handle_info(_Message, State) ->
    {noreply, State}.
