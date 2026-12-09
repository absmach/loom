%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

-module(loom_project_sup).
-behaviour(supervisor).
-export([start_link/2, start_link/3, init/1]).
start_link(P, T) -> start_link(P, T, #{}).
start_link(P, T, O) -> supervisor:start_link(?MODULE, {P, T, O}).
init({P, T, O}) ->
    case loom_workflow:metadata(P) of
        #{definition := _} ->
            Children = [child(loom_task_sup, [], supervisor),
                child(loom_worker_sup, [unregistered], supervisor),
                child(loom_job_sup, [unregistered], supervisor),
                child(loom_project_coordinator, [self(), P, T, O], worker),
                child(loom_scheduler, [self(), P, O], worker)],
            {ok, {#{strategy => one_for_all, intensity => 5, period => 10}, Children}};
        _ -> {stop, structured_workflow_required}
    end.
child(Module, Args, Type) ->
    #{id => Module, start => {Module, start_link, Args}, restart => permanent,
      shutdown => case Type of supervisor -> infinity; worker -> 5000 end, type => Type}.
