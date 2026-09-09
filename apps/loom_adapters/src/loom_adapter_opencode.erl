%% OpenCode worker; model accepts provider/model, including ollama/phi4-mini.
-module(loom_adapter_opencode).
-behaviour(loom_worker_adapter).
-export([run/2, build_prompt/1, default_args/1, default_args/2]).

run(Package, Options) ->
    loom_worker_cli:run(?MODULE, "opencode", default_args(Package, Options), Package, Options).

build_prompt(Package) -> loom_worker_prompt:build(Package).
default_args(Package) -> default_args(Package, #{}).
default_args(Package, Options) ->
    ["run"] ++ loom_worker_cli:model_args(Options) ++
    maps:get(extra_args, Options, []) ++ [build_prompt(Package)].
