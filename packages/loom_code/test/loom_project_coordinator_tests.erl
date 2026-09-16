-module(loom_project_coordinator_tests).

-include_lib("eunit/include/eunit.hrl").
-include("loom_code_store.hrl").

setup() ->
    application:set_env(loom_code_store, backend, loom_code_store_ets),
    ok = loom_code_store:init().

wait_until(Fun) -> wait_until(Fun, 100).
wait_until(_Fun, 0) -> erlang:error(wait_until_timeout);
wait_until(Fun, N) ->
    case Fun() of
        true -> ok;
        false ->
            timer:sleep(10),
            wait_until(Fun, N - 1)
    end.

task_status(CoordPid, TaskId) ->
    #{task_status := Statuses} = loom_code_project_coordinator:get_status(CoordPid),
    maps:get(TaskId, Statuses, undefined).

find_coordinator(ProjSup) ->
    {value, {_, Pid, _, _}} =
        lists:search(fun({Id, _, _, _}) -> Id =:= loom_code_project_coordinator end, supervisor:which_children(ProjSup)),
    Pid.

run_to_completion(Pid) ->
    ok = loom_code_task:start_running(Pid),
    ok = loom_code_task:complete_running(Pid, #{}),
    ok = loom_code_task:validation_result(Pid, succeeded),
    ok = loom_code_task:review_result(Pid, accept).

dependency_chain_and_completion_test() ->
    setup(),
    ProjectId = <<"proj-1">>,
    Project = #project{id = ProjectId, requested_by = <<"team">>},
    TA = #task{id = <<"a">>, project_id = ProjectId, dependencies = []},
    TB = #task{id = <<"b">>, project_id = ProjectId, dependencies = [<<"a">>]},
    {ok, ProjSup} = loom_code_project_sup:start_link(Project, [TA, TB]),
    CoordPid = find_coordinator(ProjSup),

    wait_until(fun() -> task_status(CoordPid, <<"a">>) =:= ready end),
    ?assertEqual(waiting_dependencies, task_status(CoordPid, <<"b">>)),

    APid = loom_code_project_coordinator:get_task_pid(CoordPid, <<"a">>),
    run_to_completion(APid),
    wait_until(fun() -> task_status(CoordPid, <<"a">>) =:= completed end),

    wait_until(fun() -> task_status(CoordPid, <<"b">>) =:= ready end),
    BPid = loom_code_project_coordinator:get_task_pid(CoordPid, <<"b">>),
    run_to_completion(BPid),

    wait_until(fun() ->
        #{project := P} = loom_code_project_coordinator:get_status(CoordPid),
        P#project.status =:= completed
    end),
    {ok, StoredProject} = loom_code_store:get(projects, ProjectId),
    ?assertEqual(completed, StoredProject#project.status),

    Types = [E#event.type || E <- loom_code_store:list_events(ProjectId)],
    ?assert(lists:member(project_created, Types)),
    ?assert(lists:member(project_completed, Types)).

independent_tasks_both_become_ready_test() ->
    setup(),
    ProjectId = <<"proj-2">>,
    Project = #project{id = ProjectId, requested_by = <<"team">>},
    TA = #task{id = <<"x">>, project_id = ProjectId, dependencies = []},
    TB = #task{id = <<"y">>, project_id = ProjectId, dependencies = []},
    {ok, ProjSup} = loom_code_project_sup:start_link(Project, [TA, TB]),
    CoordPid = find_coordinator(ProjSup),
    wait_until(fun() -> task_status(CoordPid, <<"x">>) =:= ready end),
    wait_until(fun() -> task_status(CoordPid, <<"y">>) =:= ready end).

%% Triggers a one_for_all restart by killing any permanent project sibling
%% (the exact mechanism any coordinator crash would use) and waits for the
%% project_coordinator to come back as a new process. Returns the new
%% coordinator pid.
restart_project(ProjSup, OldCoordPid) ->
    {loom_code_scheduler, Scheduler, _, _} = lists:keyfind(loom_code_scheduler, 1, supervisor:which_children(ProjSup)),
    CoordRef = monitor(process, OldCoordPid),
    exit(Scheduler, shutdown),
    receive {'DOWN', CoordRef, process, OldCoordPid, _} -> ok after 2000 -> error(project_did_not_restart) end,
    wait_until(fun() ->
        case lists:keyfind(loom_code_project_coordinator, 1, supervisor:which_children(ProjSup)) of
            {_, Pid, _, _} when is_pid(Pid), Pid =/= OldCoordPid -> true;
            _ -> false
        end
    end),
    find_coordinator(ProjSup).

restart_resumes_a_ready_task_and_reactivates_the_project_test() ->
    setup(),
    ProjectId = <<"proj-restart-ready">>,
    Project = #project{id = ProjectId, requested_by = <<"team">>},
    Task = #task{id = <<"restart-task">>, project_id = ProjectId, dependencies = []},
    {ok, ProjSup} = loom_code_project_sup:start_link(Project, [Task]),
    unlink(ProjSup),
    CoordPid = find_coordinator(ProjSup),
    wait_until(fun() -> task_status(CoordPid, <<"restart-task">>) =:= ready end),

    NewCoord = restart_project(ProjSup, CoordPid),

    #{project := StoredProject, task_pids := TaskPids} = loom_code_project_coordinator:get_status(NewCoord),
    ?assertEqual(active, StoredProject#project.status),
    ?assertEqual([<<"restart-task">>], maps:keys(TaskPids)),
    wait_until(fun() -> task_status(NewCoord, <<"restart-task">>) =:= ready end),

    Types = [E#event.type || E <- loom_code_store:list_events(ProjectId)],
    ?assert(lists:member(project_restart_reconciled, Types)),
    ?assertNot(lists:member(project_restart_interrupted, Types)),

    unlink(ProjSup),
    exit(ProjSup, shutdown).

restart_escalates_a_running_task_with_no_recorded_worktree_test() ->
    setup(),
    ProjectId = <<"proj-restart-no-worktree">>,
    Project = #project{id = ProjectId, requested_by = <<"team">>},
    Task = #task{id = <<"restart-task">>, project_id = ProjectId, dependencies = []},
    {ok, ProjSup} = loom_code_project_sup:start_link(Project, [Task]),
    unlink(ProjSup),
    CoordPid = find_coordinator(ProjSup),
    wait_until(fun() -> task_status(CoordPid, <<"restart-task">>) =:= ready end),
    TaskPid = loom_code_project_coordinator:get_task_pid(CoordPid, <<"restart-task">>),
    ok = loom_code_task:start_running(TaskPid),
    wait_until(fun() ->
        {ok, Stored} = loom_code_store:get(tasks, <<"restart-task">>),
        Stored#task.status =:= running
    end),

    NewCoord = restart_project(ProjSup, CoordPid),

    %% A running task with no worktree on record can't be verified safe, so
    %% it fails closed to escalation -- the project still comes back active
    %% rather than the whole thing halting, since this is now a normal,
    %% single-task escalation like any other.
    #{project := StoredProject} = loom_code_project_coordinator:get_status(NewCoord),
    ?assertEqual(active, StoredProject#project.status),
    wait_until(fun() -> task_status(NewCoord, <<"restart-task">>) =:= escalated_for_human_review end),

    EscalationEvents = [E || E <- loom_code_store:list_events(ProjectId), E#event.type =:= task_restart_escalated],
    ?assertMatch([#event{task_id = <<"restart-task">>, payload = #{reason := no_worktree_recorded}}], EscalationEvents),

    unlink(ProjSup),
    exit(ProjSup, shutdown).

restart_resumes_a_running_task_with_a_clean_worktree_test() ->
    with_repo(fun(Repo, Base) ->
        setup(),
        ProjectId = <<"proj-restart-clean">>,
        Project = #project{id = ProjectId, requested_by = <<"team">>},
        Task = #task{id = <<"restart-task">>, project_id = ProjectId, dependencies = [],
                     worktree = Repo, base_commit = Base},
        {ok, ProjSup} = loom_code_project_sup:start_link(Project, [Task]),
        unlink(ProjSup),
        CoordPid = find_coordinator(ProjSup),
        wait_until(fun() -> task_status(CoordPid, <<"restart-task">>) =:= ready end),
        TaskPid = loom_code_project_coordinator:get_task_pid(CoordPid, <<"restart-task">>),
        ok = loom_code_task:start_running(TaskPid),
        wait_until(fun() ->
            {ok, Stored} = loom_code_store:get(tasks, <<"restart-task">>),
            Stored#task.status =:= running
        end),

        NewCoord = restart_project(ProjSup, CoordPid),

        #{project := StoredProject} = loom_code_project_coordinator:get_status(NewCoord),
        ?assertEqual(active, StoredProject#project.status),
        %% Clean worktree: safe to redispatch a fresh worker automatically.
        wait_until(fun() -> task_status(NewCoord, <<"restart-task">>) =:= ready end),

        unlink(ProjSup),
        exit(ProjSup, shutdown)
    end).

restart_escalates_a_running_task_with_a_dirty_worktree_test() ->
    with_repo(fun(Repo, Base) ->
        setup(),
        ProjectId = <<"proj-restart-dirty">>,
        Project = #project{id = ProjectId, requested_by = <<"team">>},
        Task = #task{id = <<"restart-task">>, project_id = ProjectId, dependencies = [],
                     worktree = Repo, base_commit = Base},
        {ok, ProjSup} = loom_code_project_sup:start_link(Project, [Task]),
        unlink(ProjSup),
        CoordPid = find_coordinator(ProjSup),
        wait_until(fun() -> task_status(CoordPid, <<"restart-task">>) =:= ready end),
        TaskPid = loom_code_project_coordinator:get_task_pid(CoordPid, <<"restart-task">>),
        ok = loom_code_task:start_running(TaskPid),
        wait_until(fun() ->
            {ok, Stored} = loom_code_store:get(tasks, <<"restart-task">>),
            Stored#task.status =:= running
        end),
        %% Simulate the coding agent having actually committed work before
        %% the restart hit.
        ok = file:write_file(filename:join(Repo, "new.txt"), <<"work in progress">>),
        git(Repo, ["add", "."]),
        git(Repo, ["commit", "-m", "Agent committed before the restart"]),

        NewCoord = restart_project(ProjSup, CoordPid),

        #{project := StoredProject} = loom_code_project_coordinator:get_status(NewCoord),
        ?assertEqual(active, StoredProject#project.status),
        wait_until(fun() -> task_status(NewCoord, <<"restart-task">>) =:= escalated_for_human_review end),

        EscalationEvents = [E || E <- loom_code_store:list_events(ProjectId), E#event.type =:= task_restart_escalated],
        ?assertMatch([#event{task_id = <<"restart-task">>,
                              payload = #{reason := running_interrupted_with_worktree_changes}}], EscalationEvents),

        unlink(ProjSup),
        exit(ProjSup, shutdown)
    end).

with_repo(Fun) ->
    Repo = filename:join("/tmp", "loom-coordinator-restart-" ++ integer_to_list(erlang:system_time(nanosecond)) ++ "-" ++ integer_to_list(erlang:unique_integer([positive]))),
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
    git_collect(Port, []).

git_collect(Port, Acc) ->
    receive
        {Port, {data, Data}} -> git_collect(Port, [Acc, Data]);
        {Port, {exit_status, 0}} -> iolist_to_binary(Acc);
        {Port, {exit_status, Code}} -> error({git_failed, Code, iolist_to_binary(Acc)})
    after 5000 -> error(git_timeout)
    end.

needs_restart_reconciliation_test_() ->
    Base = #project{id = <<"p">>},
    Interrupted = fun(Reason) ->
        #{status => interrupted, reason => Reason, round => 0, history => []}
    end,
    [
        ?_assertNot(loom_code_project_coordinator:needs_restart_reconciliation(
            Base#project{status = completed})),
        ?_assert(loom_code_project_coordinator:needs_restart_reconciliation(
            Base#project{status = active})),
        ?_assert(loom_code_project_coordinator:needs_restart_reconciliation(
            Base#project{status = evaluating})),
        ?_assert(loom_code_project_coordinator:needs_restart_reconciliation(
            Base#project{status = escalated_for_human_review})),
        %% A failed project needs reconstruction only when that status was
        %% produced by an unresolved restart interruption, not an ordinary
        %% workflow failure (max retries, rejected review, denied acceptance).
        ?_assert(loom_code_project_coordinator:needs_restart_reconciliation(
            Base#project{status = failed,
                acceptance = Interrupted(project_restart_requires_reconciliation)})),
        ?_assert(loom_code_project_coordinator:needs_restart_reconciliation(
            Base#project{status = failed,
                acceptance = Interrupted(acceptance_restart_requires_reconciliation)})),
        ?_assertNot(loom_code_project_coordinator:needs_restart_reconciliation(
            Base#project{status = failed,
                acceptance = #{status => disabled, round => 0, history => []}})),
        ?_assertNot(loom_code_project_coordinator:needs_restart_reconciliation(
            Base#project{status = failed,
                acceptance = Interrupted(acceptance_round_limit)}))
    ].
