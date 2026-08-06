-module(loom_merge_coordinator_tests).

-include_lib("eunit/include/eunit.hrl").
-include_lib("loom_store/include/loom_store.hrl").

-export([merge/2]).

trusted_merge_completes_project_test() ->
    ProjectId = <<"merge-trusted">>,
    Task = task(ProjectId, <<"root">>, []),
    with_project(ProjectId, trusted, [Task], #{notify_merge => true}, fun(ProjectSup, Coordinator, MergeCoordinator) ->
        TaskPid = complete_task(Coordinator, Task#task.id),
        receive {merge_called, TaskId, _} -> ?assertEqual(Task#task.id, TaskId) after 1000 -> error(merge_not_called) end,
        wait_until(fun() -> project_status(ProjectId) =:= completed end),
        [StoredMerge] = merges_for(Task#task.id),
        ?assertEqual(completed, StoredMerge#merge.status),
        ?assertEqual(automatic, StoredMerge#merge.approved_by),
        ?assertEqual(<<"test-sha">>, StoredMerge#merge.commit_sha),
        ?assertEqual(completed, (loom_task:get_task(TaskPid))#task.status),
        ?assert(maps:is_key(Task#task.id, maps:get(merged, loom_merge_coordinator:status(MergeCoordinator)))),
        stop_project(ProjectSup)
    end).

supervised_merge_waits_for_approval_test() ->
    ProjectId = <<"merge-supervised">>,
    Task = task(ProjectId, <<"root">>, []),
    with_project(ProjectId, supervised, [Task], #{notify_merge => true}, fun(ProjectSup, Coordinator, MergeCoordinator) ->
        _ = complete_task(Coordinator, Task#task.id),
        wait_until(fun() ->
            maps:is_key(Task#task.id, maps:get(pending_approval, loom_merge_coordinator:status(MergeCoordinator)))
        end),
        ?assertNotEqual(completed, project_status(ProjectId)),
        receive {merge_called, _, _} -> error(merged_without_approval) after 50 -> ok end,
        ok = loom_merge_coordinator:approve(MergeCoordinator, Task#task.id, <<"alice">>),
        receive {merge_called, TaskId, _} -> ?assertEqual(Task#task.id, TaskId) after 1000 -> error(merge_not_called) end,
        wait_until(fun() -> project_status(ProjectId) =:= completed end),
        [StoredMerge] = merges_for(Task#task.id),
        ?assertEqual(<<"alice">>, StoredMerge#merge.approved_by),
        stop_project(ProjectSup)
    end).

dependency_waits_until_prerequisite_is_merged_test() ->
    ProjectId = <<"merge-order">>,
    Root = task(ProjectId, <<"root">>, []),
    Dependent = task(ProjectId, <<"dependent">>, [Root#task.id]),
    Options = #{block_task => Root#task.id, notify_merge => true},
    with_project(ProjectId, trusted, [Root, Dependent], Options,
        fun(ProjectSup, Coordinator, _MergeCoordinator) ->
            _ = complete_task(Coordinator, Root#task.id),
            MergePid = receive
                {merge_called, RootId, Pid} ->
                    ?assertEqual(Root#task.id, RootId),
                    Pid
            after 1000 -> error(merge_not_called)
            end,
            DependentPid = wait_for_task(Coordinator, Dependent#task.id),
            ?assertEqual(waiting_dependencies, (loom_task:get_task(DependentPid))#task.status),
            MergePid ! continue_merge,
            wait_until(fun() -> (loom_task:get_task(DependentPid))#task.status =:= ready end),
            stop_project(ProjectSup)
        end).

merge_conflict_is_persisted_and_retryable_test() ->
    ProjectId = <<"merge-conflict">>,
    Task = task(ProjectId, <<"root">>, []),
    Options = #{merge_result => {error, {rebase_conflict, 1, "CONFLICT"}}},
    with_project(ProjectId, trusted, [Task], Options, fun(ProjectSup, Coordinator, MergeCoordinator) ->
        _ = complete_task(Coordinator, Task#task.id),
        wait_until(fun() -> maps:is_key(Task#task.id, maps:get(failed, loom_merge_coordinator:status(MergeCoordinator))) end),
        [StoredMerge] = merges_for(Task#task.id),
        ?assertEqual(failed, StoredMerge#merge.status),
        ?assertNotEqual(completed, project_status(ProjectId)),
        EventTypes = [Event#event.type || Event <- loom_store:list_events(ProjectId)],
        ?assert(lists:member(merge_conflict_detected, EventTypes)),
        ?assertEqual(ok, loom_merge_coordinator:retry(MergeCoordinator, Task#task.id)),
        stop_project(ProjectSup)
    end).

merge(Task, Options) ->
    TestPid = maps:get(test_pid, Options),
    case maps:get(notify_merge, Options, false) of
        true -> TestPid ! {merge_called, Task#task.id, self()};
        false -> ok
    end,
    case maps:get(block_task, Options, undefined) of
        TaskId when TaskId =:= Task#task.id -> receive continue_merge -> ok end;
        _ -> ok
    end,
    maps:get(merge_result, Options, {ok, #{commit_sha => <<"test-sha">>}}).

task(ProjectId, Name, Dependencies) ->
    #task{
        id = <<ProjectId/binary, "/", Name/binary>>,
        project_id = ProjectId,
        dependencies = Dependencies
    }.

with_project(ProjectId, Autonomy, Tasks, ExtraOptions, Test) ->
    application:set_env(loom_store, backend, loom_store_ets),
    ok = loom_store:init(),
    Project = #project{id = ProjectId, requested_by = <<"merge-test">>, autonomy_level = Autonomy},
    Options = maps:merge(#{merge_enabled => true, merge_backend => ?MODULE, test_pid => self()}, ExtraOptions),
    {ok, ProjectSup} = loom_project_sup:start_link(Project, Tasks, Options),
    Coordinator = find_child(ProjectSup, loom_project_coordinator),
    MergeCoordinator = find_child(ProjectSup, loom_merge_coordinator),
    Test(ProjectSup, Coordinator, MergeCoordinator).

complete_task(Coordinator, TaskId) ->
    TaskPid = wait_for_task(Coordinator, TaskId),
    wait_until(fun() -> (loom_task:get_task(TaskPid))#task.status =:= ready end),
    ok = loom_task:start_running(TaskPid),
    ok = loom_task:complete_running(TaskPid, #{exit_status => 0}),
    ok = loom_task:validation_result(TaskPid, succeeded, #{status => succeeded}),
    ok = loom_task:review_result(TaskPid, accept, #{verdict => accept}),
    TaskPid.

project_status(ProjectId) ->
    {ok, Project} = loom_store:get(projects, ProjectId),
    Project#project.status.

merges_for(TaskId) ->
    loom_store:list_by(merges, fun(Merge) -> Merge#merge.task_id =:= TaskId end).

wait_for_task(Coordinator, TaskId) ->
    wait_until(fun() ->
        #{task_pids := Pids} = loom_project_coordinator:get_status(Coordinator),
        maps:is_key(TaskId, Pids)
    end),
    loom_project_coordinator:get_task_pid(Coordinator, TaskId).

find_child(Sup, Id) ->
    {Id, Pid, _, _} = lists:keyfind(Id, 1, supervisor:which_children(Sup)),
    Pid.

stop_project(ProjectSup) ->
    unlink(ProjectSup),
    ok = gen_server:stop(ProjectSup, shutdown, 5000).

wait_until(Fun) -> wait_until(Fun, 200).
wait_until(_Fun, 0) -> erlang:error(wait_until_timeout);
wait_until(Fun, Attempts) ->
    case Fun() of
        true -> ok;
        false -> timer:sleep(10), wait_until(Fun, Attempts - 1)
    end.
