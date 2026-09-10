-module(loom_repo_manager_tests).

-include_lib("eunit/include/eunit.hrl").
-include_lib("loom_store/include/loom_store.hrl").

dependent_workspace_uses_integrated_target_and_root_honors_pin_test() ->
    {Repo, WorktreesRoot} = make_repo(),
    {ok, Baseline} = loom_repo_manager:current_commit(Repo),
    ok = file:write_file(filename:join(Repo, "README.md"), <<"predecessor integrated\n">>),
    ok = run_git_ok(Repo, ["commit", "-am", "Integrate predecessor"]),
    {ok, Current} = loom_repo_manager:current_commit(Repo),
    {ok, Manager} = loom_repo_manager:start_link(#{repo_path => Repo, worktrees_root => WorktreesRoot,
        base_ref => Baseline, target_branch => "main", merge_enabled => true}),
    try
        {ok, Root} = loom_repo_manager:prepare_workspace(Manager,
            #task{id = <<"root">>, project_id = <<"p">>, base_commit = Baseline}),
        ?assertEqual(Baseline, Root#task.base_commit),
        {ok, Dependent} = loom_repo_manager:prepare_workspace(Manager,
            #task{id = <<"dependent">>, project_id = <<"p">>, dependencies = [<<"root">>]}),
        ?assertEqual(Current, Dependent#task.base_commit),
        ?assertEqual({ok, <<"predecessor integrated\n">>}, file:read_file(filename:join(Dependent#task.worktree, "README.md"))),
        cleanup(Repo, Root#task.worktree), cleanup(Repo, Dependent#task.worktree)
    after gen_server:stop(Manager) end.

prepare_workspace_creates_branch_and_worktree_test() ->
    {Repo, WorktreesRoot} = make_repo(),
    Task = #task{id = <<"add-message">>, project_id = <<"p1">>},

    {ok, Prepared} = loom_repo_manager:prepare_workspace(Repo, WorktreesRoot, Task),

    ?assertEqual("loom/task-add-message", Prepared#task.branch),
    ?assert(filelib:is_dir(Prepared#task.worktree)),
    ?assertMatch({ok, _}, run_git(Prepared#task.worktree, ["rev-parse", "--verify", Prepared#task.branch])),
    cleanup(Repo, Prepared#task.worktree).

diff_and_commits_since_base_test() ->
    {Repo, WorktreesRoot} = make_repo(),
    Task = #task{id = <<"change-readme">>, project_id = <<"p1">>},
    {ok, Prepared} = loom_repo_manager:prepare_workspace(Repo, WorktreesRoot, Task),

    ok = file:write_file(filename:join(Prepared#task.worktree, "README.md"), <<"hello\nfrom loom\n">>),
    {ok, Diff} = loom_repo_manager:diff(Prepared#task.worktree, Prepared#task.base_commit),
    ?assert(string:find(Diff, "+from loom") =/= nomatch),

    ok = run_git_ok(Prepared#task.worktree, ["add", "README.md"]),
    ok = run_git_ok(Prepared#task.worktree, ["commit", "-m", "Update README"]),
    {ok, Commits} = loom_repo_manager:commits_since(Prepared#task.worktree, Prepared#task.base_commit),
    ?assertEqual(1, length(Commits)),
    cleanup(Repo, Prepared#task.worktree).

checkout_moves_worktree_to_requested_ref_test() ->
    {Repo, WorktreesRoot} = make_repo(),
    Task = #task{id = <<"checkout">>, project_id = <<"p1">>},
    {ok, Prepared} = loom_repo_manager:prepare_workspace(Repo, WorktreesRoot, Task),
    BaseCommit = Prepared#task.base_commit,

    ok = file:write_file(filename:join(Prepared#task.worktree, "README.md"), <<"changed\n">>),
    ok = run_git_ok(Prepared#task.worktree, ["add", "README.md"]),
    ok = run_git_ok(Prepared#task.worktree, ["commit", "-m", "Change README"]),
    {ok, NewCommit0} = run_git(Prepared#task.worktree, ["rev-parse", "HEAD"]),
    NewCommit = string:trim(NewCommit0),
    ?assertNotEqual(BaseCommit, NewCommit),

    ok = loom_repo_manager:checkout(Prepared#task.worktree, BaseCommit),
    {ok, CheckedOut0} = run_git(Prepared#task.worktree, ["rev-parse", "HEAD"]),
    ?assertEqual(BaseCommit, string:trim(CheckedOut0)),
    cleanup(Repo, Prepared#task.worktree).

cleanup_removes_worktree_test() ->
    {Repo, WorktreesRoot} = make_repo(),
    Task = #task{id = <<"cleanup">>, project_id = <<"p1">>},
    {ok, Prepared} = loom_repo_manager:prepare_workspace(Repo, WorktreesRoot, Task),

    ok = loom_repo_manager:cleanup_worktree(Repo, Prepared#task.worktree),

    ?assertNot(filelib:is_dir(Prepared#task.worktree)).

make_repo() ->
    Suffix = integer_to_list(erlang:system_time(nanosecond)) ++ "-" ++
        integer_to_list(erlang:unique_integer([positive])),
    Root = filename:join("/tmp", "loom-repo-manager-" ++ Suffix),
    Repo = filename:join(Root, "repo"),
    WorktreesRoot = filename:join(Root, "worktrees"),
    ok = filelib:ensure_dir(filename:join(Repo, ".keep")),
    ok = run_git_ok(Repo, ["init", "-b", "main"]),
    ok = run_git_ok(Repo, ["config", "user.email", "loom@example.invalid"]),
    ok = run_git_ok(Repo, ["config", "user.name", "Loom Test"]),
    ok = file:write_file(filename:join(Repo, "README.md"), <<"hello\n">>),
    ok = run_git_ok(Repo, ["add", "README.md"]),
    ok = run_git_ok(Repo, ["commit", "-m", "Initial commit"]),
    {Repo, WorktreesRoot}.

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
        {Port, {data, Data}} ->
            collect(Port, [Acc, Data]);
        {Port, {exit_status, 0}} ->
            {ok, unicode:characters_to_list(iolist_to_binary(Acc))};
        {Port, {exit_status, Status}} ->
            {error, {Status, unicode:characters_to_list(iolist_to_binary(Acc))}}
    end.
