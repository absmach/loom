%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%%%-------------------------------------------------------------------
%% @doc loom_store public API
%% @end
%%%-------------------------------------------------------------------

-module(loom_store_app).

-behaviour(application).

-export([start/2, stop/1]).

start(_StartType, _StartArgs) ->
    loom_store_sup:start_link().

stop(_State) ->
    ok.

%% internal functions
