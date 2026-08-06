-module(loom_adapters_sup).

-behaviour(supervisor).

-export([start_link/0]).
-export([init/1]).

start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    Children = [
        #{
            id => loom_worker_sup,
            start => {loom_worker_sup, start_link, []},
            restart => permanent,
            shutdown => infinity,
            type => supervisor,
            modules => [loom_worker_sup]
        }
    ],
    {ok, {#{strategy => one_for_one, intensity => 1, period => 5}, Children}}.
