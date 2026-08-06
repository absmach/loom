%%%-------------------------------------------------------------------
%% @doc loom public API
%% @end
%%%-------------------------------------------------------------------

-module(loom_app).

-behaviour(application).

-export([start/2, stop/1]).

start(_StartType, _StartArgs) ->
    loom_sup:start_link().

stop(_State) ->
    ok.

%% internal functions
