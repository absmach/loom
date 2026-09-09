%% Local codex coding worker. Tool permissions follow the CLI configuration.
-module(loom_adapter_codex).
-behaviour(loom_worker_adapter).
-export([run/2, default_args/1, default_args/2]).

run(Package, Options) ->
    loom_worker_cli:run(?MODULE, "codex", default_args(Package, Options), Package, Options).

default_args(Package) -> default_args(Package, #{}).
default_args(Package, Options) ->
    Extra = maps:get(extra_args, Options, []),
    %% Automatic approval review selects workspace-write itself; the CLI rejects
    %% combining it with an explicit --sandbox flag.
    Sandbox = case lists:member("--approve-for-me", Extra) of
        true -> [];
        false -> ["--sandbox", "workspace-write"]
    end,
    ["exec"] ++ Sandbox ++ ["--json", "--color", "never"] ++
    loom_worker_cli:model_args(Options) ++ Extra ++
    [loom_worker_prompt:build(Package)].
