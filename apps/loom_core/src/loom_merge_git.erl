-module(loom_merge_git).

-include_lib("loom_store/include/loom_store.hrl").

-export([merge/2]).

merge(#task{worktree = undefined}, _Options) ->
    {error, missing_worktree};
merge(#task{branch = undefined}, _Options) ->
    {error, missing_branch};
merge(Task, Options) ->
    case maps:get(repo_path, Options, undefined) of
        undefined ->
            {error, missing_repo_path};
        RepoPath ->
            TargetBranch = maps:get(target_branch, Options, "main"),
            case maybe_rebase(Task#task.worktree, TargetBranch, Options) of
                {ok, RebaseResult} ->
                    case loom_repo_manager:merge_branch(RepoPath, TargetBranch, Task#task.branch) of
                        {ok, MergeResult} ->
                            {ok, MergeResult#{
                                source_branch => Task#task.branch,
                                target_branch => TargetBranch,
                                rebase => RebaseResult
                            }};
                        Error -> Error
                    end;
                Error -> Error
            end
    end.

maybe_rebase(_Worktree, _TargetBranch, #{rebase := false}) ->
    {ok, skipped};
maybe_rebase(Worktree, TargetBranch, _Options) ->
    loom_repo_manager:rebase_onto(Worktree, TargetBranch).
