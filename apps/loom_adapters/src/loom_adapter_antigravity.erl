%% Local agy coding worker. Tool permissions follow the CLI configuration.
-module(loom_adapter_antigravity).
-behaviour(loom_worker_adapter).
-export([run/2, default_args/1, default_args/2]).

run(Package, Options) ->
    loom_worker_cli:run(?MODULE, "agy", default_args(Package, Options), Package, Options).

default_args(Package) -> default_args(Package, #{}).
default_args(Package, Options) ->
    WorktreeArgs = case maps:get(worktree, Package, undefined) of
        undefined -> [];
        Worktree -> ["--add-dir", unicode:characters_to_list(Worktree)]
    end,
    Prompt = loom_worker_prompt:build(Package) ++
        "\nUse native file and directory tools for inspection and editing. "
        "Repository files are not artifacts: omit ArtifactMetadata when using "
        "write_to_file to create files in the assigned worktree. "
        "Shell permissions are separate from file-edit permissions. "
        "Run Git and verification commands individually; do not chain them with "
        "other shell commands such as ls, cat, cd or printf. "
        "Set each command's Cwd to the assigned worktree.",
    ["--output-format", "json"] ++ WorktreeArgs ++ loom_worker_cli:model_args(Options) ++
    maps:get(extra_args, Options, []) ++ ["-p", Prompt].
