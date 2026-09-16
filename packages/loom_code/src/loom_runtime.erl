%% Facade over the configured execution runtime. The MVP default is the
%% local OS-process runtime; later runtimes can add containers or remote
%% execution without changing Scheduler/Worker callers.
-module(loom_runtime).

-export([run/2, run/3]).

run(Command, Args) ->
    run(Command, Args, #{}).

run(Command, Args, Options) ->
    (backend()):run(Command, Args, Options).

backend() ->
    application:get_env(loom_code, runtime_backend, loom_runtime_local).
