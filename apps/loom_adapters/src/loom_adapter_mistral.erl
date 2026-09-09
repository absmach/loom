%% Local vibe coding worker. Tool permissions follow the CLI configuration.
-module(loom_adapter_mistral).
-behaviour(loom_worker_adapter).
-export([run/2, default_args/1, default_args/2]).

run(Package, Options) ->
    loom_worker_cli:run(?MODULE, "vibe", default_args(Package, Options), Package, loom_worker_cli:model_env("VIBE_ACTIVE_MODEL", Options)).

default_args(Package) -> default_args(Package, #{}).
default_args(Package, Options) ->
    ["--output", "json", "--trust"] ++ maps:get(extra_args, Options, []) ++
    ["-p", loom_worker_prompt:build(Package)].
