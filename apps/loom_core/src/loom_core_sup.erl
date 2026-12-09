%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%%%-------------------------------------------------------------------
%% @doc loom_core top level supervisor.
%% @end
%%%-------------------------------------------------------------------

-module(loom_core_sup).

-behaviour(supervisor).

-export([start_link/0]).

-export([init/1]).

-define(SERVER, ?MODULE).

start_link() ->
    supervisor:start_link({local, ?SERVER}, ?MODULE, []).

%% sup_flags() = #{strategy => strategy(),         % optional
%%                 intensity => non_neg_integer(), % optional
%%                 period => pos_integer()}        % optional
%% child_spec() = #{id => child_id(),       % mandatory
%%                  start => mfargs(),      % mandatory
%%                  restart => restart(),   % optional
%%                  shutdown => shutdown(), % optional
%%                  type => worker(),       % optional
%%                  modules => modules()}   % optional
init([]) ->
    SupFlags = #{
        strategy => one_for_all,
        intensity => 0,
        period => 1
    },
    %% Discovery wake-ups for long-polling remote workers (loom_remote_wake).
    %% The engine clock's virtual-time timers (loom_clock; idle on real time).
    {ok, {SupFlags, [loom_clock:child_spec(), loom_remote_wake:child_spec(), loom_alert_ledger:child_spec()]}}.

%% internal functions
