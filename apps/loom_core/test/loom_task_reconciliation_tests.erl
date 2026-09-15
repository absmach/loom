-module(loom_task_reconciliation_tests).

-include_lib("eunit/include/eunit.hrl").
-include_lib("loom_store/include/loom_store.hrl").

non_running_status_always_resumes_verbatim_test() ->
    lists:foreach(fun(Status) ->
        Task = #task{id = <<"t">>, project_id = <<"p">>, status = Status},
        ?assertEqual({resume, Task}, loom_task_reconciliation:reconcile(Task))
    end, [waiting_dependencies, ready, waiting_for_context, waiting_for_repair,
          validating, reviewing, escalated_for_human_review, completed, failed, cancelled]).

clean_worktree_resumes_as_ready_test() ->
    with_repo(fun(Repo, Base) ->
        Task = #task{id = <<"t">>, project_id = <<"p">>, status = running,
                     worktree = Repo, base_commit = Base},
        ?assertEqual({resume, Task#task{status = ready}},
                     loom_task_reconciliation:reconcile(Task))
    end).

new_commit_since_base_escalates_test() ->
    with_repo(fun(Repo, Base) ->
        ok = file:write_file(filename:join(Repo, "new.txt"), <<"added">>),
        git(Repo, ["add", "."]),
        git(Repo, ["commit", "-m", "Task committed work"]),
        Task = #task{id = <<"t">>, project_id = <<"p">>, status = running,
                     worktree = Repo, base_commit = Base},
        {escalate, Escalated, Reason} = loom_task_reconciliation:reconcile(Task),
        ?assertEqual(escalated_for_human_review, Escalated#task.status),
        ?assertEqual(running_interrupted_with_worktree_changes, Reason)
    end).

uncommitted_change_with_no_new_commit_escalates_test() ->
    with_repo(fun(Repo, Base) ->
        ok = file:write_file(filename:join(Repo, "README.md"), <<"edited in place">>),
        Task = #task{id = <<"t">>, project_id = <<"p">>, status = running,
                     worktree = Repo, base_commit = Base},
        {escalate, Escalated, Reason} = loom_task_reconciliation:reconcile(Task),
        ?assertEqual(escalated_for_human_review, Escalated#task.status),
        ?assertEqual(running_interrupted_with_worktree_changes, Reason)
    end).

missing_worktree_escalates_rather_than_assumes_safe_test() ->
    Task = #task{id = <<"t">>, project_id = <<"p">>, status = running,
                 worktree = "/tmp/loom-reconciliation-missing-worktree-xyz",
                 base_commit = "HEAD"},
    {escalate, Escalated, Reason} = loom_task_reconciliation:reconcile(Task),
    ?assertEqual(escalated_for_human_review, Escalated#task.status),
    ?assertEqual(worktree_inspection_failed, Reason).

no_worktree_recorded_escalates_test() ->
    Task = #task{id = <<"t">>, project_id = <<"p">>, status = running, worktree = undefined},
    ?assertEqual(
        {escalate, Task#task{status = escalated_for_human_review}, no_worktree_recorded},
        loom_task_reconciliation:reconcile(Task)
    ).

with_repo(Fun) ->
    Repo = filename:join("/tmp", "loom-reconciliation-test-" ++ integer_to_list(erlang:system_time(nanosecond)) ++ "-" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = file:make_dir(Repo),
    git(Repo, ["init", "-b", "main"]),
    git(Repo, ["config", "user.name", "Loom test"]),
    git(Repo, ["config", "user.email", "test@example.invalid"]),
    ok = file:write_file(filename:join(Repo, "README.md"), <<"baseline\n">>),
    git(Repo, ["add", "."]),
    git(Repo, ["commit", "-m", "Initial fixture"]),
    {ok, Base} = loom_repo_manager:current_commit(Repo),
    try Fun(Repo, Base) after file:del_dir_r(Repo) end.

git(Repo, Args) ->
    Port = open_port({spawn_executable, os:find_executable("git")},
        [in, binary, exit_status, stderr_to_stdout, {cd, Repo}, {args, Args}]),
    collect(Port, []).

collect(Port, Acc) ->
    receive
        {Port, {data, Data}} -> collect(Port, [Acc, Data]);
        {Port, {exit_status, 0}} -> iolist_to_binary(Acc);
        {Port, {exit_status, Code}} -> error({git_failed, Code, iolist_to_binary(Acc)})
    after 5000 -> error(git_timeout)
    end.
