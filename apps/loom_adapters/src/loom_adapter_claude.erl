%% Local claude coding worker. Tool permissions follow the CLI configuration.
-module(loom_adapter_claude).
-behaviour(loom_worker_adapter).
-export([run/2, default_args/1, default_args/2]).

run(Package, Options) ->
    loom_worker_cli:run(?MODULE, "claude", default_args(Package, Options), Package, Options).

default_args(Package) -> default_args(Package, #{}).
default_args(Package, Options) ->
    ["--output-format", "json", "--no-session-persistence", "--permission-mode", "acceptEdits"] ++ loom_worker_cli:model_args(Options) ++
    maps:get(extra_args, Options, []) ++ ["-p", loom_worker_prompt:build(Package)].
