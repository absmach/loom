-module(loom_runtime_app).

-behaviour(application).

-export([start/2, stop/1]).

start(_StartType, _StartArgs) ->
    loom_runtime_sup:start_link().

stop(_State) ->
    ok.
