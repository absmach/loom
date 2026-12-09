%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Ties one-shot background jobs (validation, review) to the project's
%% supervision tree. A coordinator-crash-triggered one_for_all restart
%% terminates every job here along with everything else, instead of leaving
%% an unlinked spawn_monitor process orphaned to finish into a dead mailbox.
-module(loom_job_sup).

-behaviour(supervisor).

-export([start_link/0, start_link/1, start_job/2]).
-export([init/1]).

start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

start_link(unregistered) ->
    supervisor:start_link(?MODULE, []).

start_job(Supervisor, Fun) ->
    supervisor:start_child(Supervisor, [Fun]).

init([]) ->
    ChildSpec = #{
        id => loom_job,
        start => {loom_job, start_link, []},
        restart => temporary,
        %% The job never traps exits, so exit(Pid, shutdown) already kills it
        %% instantly; brutal_kill skips a pointless per-job wait on teardown.
        shutdown => brutal_kill,
        type => worker,
        modules => [loom_job]
    },
    {ok, {#{strategy => simple_one_for_one, intensity => 5, period => 10}, [ChildSpec]}}.
