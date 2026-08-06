-module(loom_worker_sup).

-behaviour(supervisor).

-export([start_link/0, start_worker/3, stop_worker/1]).
-export([init/1]).

start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

start_worker(Adapter, TaskPackage, Options) ->
    supervisor:start_child(?MODULE, [Adapter, TaskPackage, Options]).

stop_worker(Pid) ->
    supervisor:terminate_child(?MODULE, Pid).

init([]) ->
    Worker = #{
        id => loom_worker,
        start => {loom_worker, start_link, []},
        restart => temporary,
        shutdown => 5000,
        type => worker,
        modules => [loom_worker]
    },
    {ok, {#{strategy => simple_one_for_one, intensity => 5, period => 10}, [Worker]}}.
