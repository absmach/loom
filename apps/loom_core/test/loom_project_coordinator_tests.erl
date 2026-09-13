-module(loom_project_coordinator_tests).

-include_lib("eunit/include/eunit.hrl").
-include_lib("loom_store/include/loom_store.hrl").

setup() ->
    application:set_env(loom_store, backend, loom_store_ets),
    ok = loom_store:init().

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
    #{task_status := Statuses} = loom_project_coordinator:get_status(CoordPid),
    maps:get(TaskId, Statuses, undefined).

find_coordinator(ProjSup) ->
    {value, {_, Pid, _, _}} =
        lists:search(fun({Id, _, _, _}) -> Id =:= loom_project_coordinator end, supervisor:which_children(ProjSup)),
    Pid.

run_to_completion(Pid) ->
    ok = loom_task:start_running(Pid),
    ok = loom_task:complete_running(Pid, #{}),
    ok = loom_task:validation_result(Pid, succeeded),
    ok = loom_task:review_result(Pid, accept).

dependency_chain_and_completion_test() ->
    setup(),
    ProjectId = <<"proj-1">>,
    Project = #project{id = ProjectId, requested_by = <<"team">>},
    TA = #task{id = <<"a">>, project_id = ProjectId, dependencies = []},
    TB = #task{id = <<"b">>, project_id = ProjectId, dependencies = [<<"a">>]},
    {ok, ProjSup} = loom_project_sup:start_link(Project, [TA, TB]),
    CoordPid = find_coordinator(ProjSup),

    wait_until(fun() -> task_status(CoordPid, <<"a">>) =:= ready end),
    ?assertEqual(waiting_dependencies, task_status(CoordPid, <<"b">>)),

    APid = loom_project_coordinator:get_task_pid(CoordPid, <<"a">>),
    run_to_completion(APid),
    wait_until(fun() -> task_status(CoordPid, <<"a">>) =:= completed end),

    wait_until(fun() -> task_status(CoordPid, <<"b">>) =:= ready end),
    BPid = loom_project_coordinator:get_task_pid(CoordPid, <<"b">>),
    run_to_completion(BPid),

    wait_until(fun() ->
        #{project := P} = loom_project_coordinator:get_status(CoordPid),
        P#project.status =:= completed
    end),
    {ok, StoredProject} = loom_store:get(projects, ProjectId),
    ?assertEqual(completed, StoredProject#project.status),

    Types = [E#event.type || E <- loom_store:list_events(ProjectId)],
    ?assert(lists:member(project_created, Types)),
    ?assert(lists:member(project_completed, Types)).

independent_tasks_both_become_ready_test() ->
    setup(),
    ProjectId = <<"proj-2">>,
    Project = #project{id = ProjectId, requested_by = <<"team">>},
    TA = #task{id = <<"x">>, project_id = ProjectId, dependencies = []},
    TB = #task{id = <<"y">>, project_id = ProjectId, dependencies = []},
    {ok, ProjSup} = loom_project_sup:start_link(Project, [TA, TB]),
    CoordPid = find_coordinator(ProjSup),
    wait_until(fun() -> task_status(CoordPid, <<"x">>) =:= ready end),
    wait_until(fun() -> task_status(CoordPid, <<"y">>) =:= ready end).

restart_without_acceptance_preserves_history_and_does_not_replay_test() ->
    setup(),
    ProjectId = <<"proj-restart">>,
    Project = #project{id = ProjectId, requested_by = <<"team">>},
    Task = #task{id = <<"restart-task">>, project_id = ProjectId, dependencies = []},
    {ok, ProjSup} = loom_project_sup:start_link(Project, [Task]),
    unlink(ProjSup),
    CoordPid = find_coordinator(ProjSup),
    wait_until(fun() -> task_status(CoordPid, <<"restart-task">>) =:= ready end),
    TaskPid = loom_project_coordinator:get_task_pid(CoordPid, <<"restart-task">>),
    ok = loom_task:start_running(TaskPid),
    wait_until(fun() ->
        {ok, Stored} = loom_store:get(tasks, <<"restart-task">>),
        Stored#task.status =:= running
    end),

    %% Kill any permanent project sibling: a one_for_all restart tears every
    %% child down and recreates them, exactly as any coordinator crash would.
    {loom_scheduler, Scheduler, _, _} = lists:keyfind(loom_scheduler, 1, supervisor:which_children(ProjSup)),
    CoordRef = monitor(process, CoordPid),
    exit(Scheduler, shutdown),
    receive {'DOWN', CoordRef, process, CoordPid, _} -> ok after 2000 -> error(project_did_not_restart) end,
    wait_until(fun() ->
        case lists:keyfind(loom_project_coordinator, 1, supervisor:which_children(ProjSup)) of
            {_, Pid, _, _} when is_pid(Pid), Pid =/= CoordPid -> true;
            _ -> false
        end
    end),
    NewCoord = find_coordinator(ProjSup),

    #{project := StoredProject, task_pids := TaskPids} = loom_project_coordinator:get_status(NewCoord),
    ?assertEqual(failed, StoredProject#project.status),
    Acceptance = StoredProject#project.acceptance,
    ?assertEqual(interrupted, maps:get(status, Acceptance)),
    ?assertEqual(project_restart_requires_reconciliation, maps:get(reason, Acceptance)),
    %% No tasks were replayed: the graph did not restart from the original submission.
    ?assertEqual(#{}, TaskPids),

    {ok, StoredAfter} = loom_store:get(tasks, <<"restart-task">>),
    ?assertEqual(running, StoredAfter#task.status),

    Types = [E#event.type || E <- loom_store:list_events(ProjectId)],
    ?assert(lists:member(project_restart_interrupted, Types)),

    unlink(ProjSup),
    exit(ProjSup, shutdown).

needs_restart_reconciliation_test_() ->
    Base = #project{id = <<"p">>},
    Interrupted = fun(Reason) ->
        #{status => interrupted, reason => Reason, round => 0, history => []}
    end,
    [
        ?_assertNot(loom_project_coordinator:needs_restart_reconciliation(
            Base#project{status = completed})),
        ?_assert(loom_project_coordinator:needs_restart_reconciliation(
            Base#project{status = active})),
        ?_assert(loom_project_coordinator:needs_restart_reconciliation(
            Base#project{status = evaluating})),
        ?_assert(loom_project_coordinator:needs_restart_reconciliation(
            Base#project{status = escalated_for_human_review})),
        %% A failed project needs reconstruction only when that status was
        %% produced by an unresolved restart interruption, not an ordinary
        %% workflow failure (max retries, rejected review, denied acceptance).
        ?_assert(loom_project_coordinator:needs_restart_reconciliation(
            Base#project{status = failed,
                acceptance = Interrupted(project_restart_requires_reconciliation)})),
        ?_assert(loom_project_coordinator:needs_restart_reconciliation(
            Base#project{status = failed,
                acceptance = Interrupted(acceptance_restart_requires_reconciliation)})),
        ?_assertNot(loom_project_coordinator:needs_restart_reconciliation(
            Base#project{status = failed,
                acceptance = #{status => disabled, round => 0, history => []}})),
        ?_assertNot(loom_project_coordinator:needs_restart_reconciliation(
            Base#project{status = failed,
                acceptance = Interrupted(acceptance_round_limit)}))
    ].
