%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Dynamic supervisor owning one loom_task process per task (PRD §21).
%% Unnamed on purpose: PRD §21 puts one TaskSupervisor per ProjectSupervisor,
%% so a single global-name registration would break multi-project concurrency
%% (PRD §16). Callers hold the Pid returned by start_link/0.
-module(loom_task_sup).

-behaviour(supervisor).

-export([start_link/0, start_task/3, start_task/4]).
-export([init/1]).

start_link() ->
    supervisor:start_link(?MODULE, []).

start_task(SupPid, Task, Owner) ->
    start_task(SupPid, Task, Owner, #{}).

start_task(SupPid, Task, Owner, Options) ->
    supervisor:start_child(SupPid, [Task, Owner, Options]).

init([]) ->
    SupFlags = #{strategy => simple_one_for_one, intensity => 10, period => 10},
    ChildSpec = #{
        id => loom_task,
        start => {loom_task, start_link, []},
        restart => temporary,
        shutdown => 5000,
        type => worker,
        modules => [loom_task]
    },
    {ok, {SupFlags, [ChildSpec]}}.
