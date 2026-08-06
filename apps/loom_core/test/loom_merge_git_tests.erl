-module(loom_merge_git_tests).

-include_lib("eunit/include/eunit.hrl").
-include_lib("loom_store/include/loom_store.hrl").

merge_rebases_and_integrates_branch_test() ->
    {Repo, WorktreesRoot} = make_repo(),
    Task = #task{id = <<"merge-success">>, project_id = <<"p1">>},
    {ok, Prepared} = loom_repo_manager:prepare_workspace(Repo, WorktreesRoot, Task),
    ok = file:write_file(filename:join(Prepared#task.worktree, "feature.txt"), <<"merged\n">>),
    ok = commit_all(Prepared#task.worktree, "Add feature"),

    {ok, Result} = loom_merge_git:merge(Prepared, #{repo_path => Repo}),

    ?assert(filelib:is_regular(filename:join(Repo, "feature.txt"))),
    {ok, Head} = loom_repo_manager:current_commit(Repo),
    ?assertEqual(Head, maps:get(commit_sha, Result)),
    cleanup(Repo, Prepared#task.worktree).

rebase_conflict_is_detected_and_aborted_test() ->
    {Repo, WorktreesRoot} = make_repo(),
    Task = #task{id = <<"merge-conflict">>, project_id = <<"p1">>},
    {ok, Prepared} = loom_repo_manager:prepare_workspace(Repo, WorktreesRoot, Task),
    ok = file:write_file(filename:join(Prepared#task.worktree, "README.md"), <<"feature\n">>),
    ok = commit_all(Prepared#task.worktree, "Feature edit"),
    ok = file:write_file(filename:join(Repo, "README.md"), <<"main\n">>),
    ok = commit_all(Repo, "Main edit"),

    ?assertMatch(
        {error, {rebase_conflict, _, _}},
        loom_merge_git:merge(Prepared, #{repo_path => Repo})
    ),
    {ok, RebaseState} = run_git(Prepared#task.worktree, ["status", "--porcelain"]),
    ?assertEqual("", string:trim(RebaseState)),
    cleanup(Repo, Prepared#task.worktree).

make_repo() ->
    Suffix = integer_to_list(erlang:system_time(nanosecond)) ++ "-" ++
        integer_to_list(erlang:unique_integer([positive])),
    Root = filename:join("/tmp", "loom-merge-git-" ++ Suffix),
    Repo = filename:join(Root, "repo"),
    WorktreesRoot = filename:join(Root, "worktrees"),
    ok = filelib:ensure_dir(filename:join(Repo, ".keep")),
    ok = run_git_ok(Repo, ["init", "-b", "main"]),
    ok = run_git_ok(Repo, ["config", "user.email", "loom@example.invalid"]),
    ok = run_git_ok(Repo, ["config", "user.name", "Loom Test"]),
    ok = file:write_file(filename:join(Repo, "README.md"), <<"hello\n">>),
    ok = commit_all(Repo, "Initial commit"),
    {Repo, WorktreesRoot}.

commit_all(Cwd, Message) ->
    ok = run_git_ok(Cwd, ["add", "."]),
    run_git_ok(Cwd, ["commit", "-m", Message]).

cleanup(Repo, Worktree) ->
    ?assertEqual(ok, loom_repo_manager:cleanup_worktree(Repo, Worktree)).

run_git_ok(Cwd, Args) ->
    case run_git(Cwd, Args) of
        {ok, _} -> ok;
        {error, Error} -> erlang:error({git_failed, Args, Error})
    end.

run_git(Cwd, Args) ->
    Port = open_port(
        {spawn_executable, os:find_executable("git")},
        [binary, exit_status, stderr_to_stdout, use_stdio, {cd, Cwd}, {args, Args}]
    ),
    collect(Port, []).

collect(Port, Acc) ->
    receive
        {Port, {data, Data}} -> collect(Port, [Acc, Data]);
        {Port, {exit_status, 0}} -> {ok, unicode:characters_to_list(iolist_to_binary(Acc))};
        {Port, {exit_status, Status}} ->
            {error, {Status, unicode:characters_to_list(iolist_to_binary(Acc))}}
    end.
