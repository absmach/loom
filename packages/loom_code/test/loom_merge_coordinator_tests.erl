-module(loom_merge_coordinator_tests).

-include_lib("eunit/include/eunit.hrl").
-include("loom_code_store.hrl").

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
        ?assertEqual(completed, (loom_code_task:get_task(TaskPid))#task.status),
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
            ?assertEqual(waiting_dependencies, (loom_code_task:get_task(DependentPid))#task.status),
            MergePid ! continue_merge,
            wait_until(fun() -> (loom_code_task:get_task(DependentPid))#task.status =:= ready end),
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
        EventTypes = [Event#event.type || Event <- loom_code_store:list_events(ProjectId)],
        ?assert(lists:member(merge_conflict_detected, EventTypes)),
        ?assertEqual(ok, loom_merge_coordinator:retry(MergeCoordinator, Task#task.id)),
        stop_project(ProjectSup)
    end).

restart_does_not_replay_an_already_merged_task_test() ->
    ProjectId = <<"merge-restart-replay">>,
    Task = task(ProjectId, <<"root">>, []),
    with_project(ProjectId, trusted, [Task], #{notify_merge => true}, fun(ProjectSup, Coordinator, _MergeCoordinator) ->
        _ = complete_task(Coordinator, Task#task.id),
        receive {merge_called, _, _} -> ok after 1000 -> error(merge_not_called) end,
        wait_until(fun() -> project_status(ProjectId) =:= completed end),
        ?assertEqual(1, length(merges_for(Task#task.id))),
        {_NewCoordinator, NewMergeCoordinator} = restart_project(ProjectSup, Coordinator),
        %% A restart must not re-merge an already-integrated task: a real git
        %% backend would treat it as a safe no-op, but Loom would still write
        %% a duplicate #merge{} record and (for a supervised project) re-ask
        %% the operator to approve a merge that already happened.
        receive {merge_called, _, _} -> error(task_replayed) after 200 -> ok end,
        ?assertEqual(1, length(merges_for(Task#task.id))),
        ?assert(maps:is_key(Task#task.id, maps:get(merged, loom_merge_coordinator:status(NewMergeCoordinator)))),
        ?assertEqual(completed, project_status(ProjectId)),
        stop_project(ProjectSup)
    end).

restart_preserves_a_pending_merge_approval_test() ->
    ProjectId = <<"merge-restart-pending">>,
    Task = task(ProjectId, <<"root">>, []),
    with_project(ProjectId, supervised, [Task], #{notify_merge => true}, fun(ProjectSup, Coordinator, MergeCoordinator) ->
        _ = complete_task(Coordinator, Task#task.id),
        wait_until(fun() ->
            maps:is_key(Task#task.id, maps:get(pending_approval, loom_merge_coordinator:status(MergeCoordinator)))
        end),
        receive {merge_called, _, _} -> error(merged_without_approval) after 50 -> ok end,
        {_NewCoordinator, NewMergeCoordinator} = restart_project(ProjectSup, Coordinator),
        wait_until(fun() ->
            maps:is_key(Task#task.id, maps:get(pending_approval, loom_merge_coordinator:status(NewMergeCoordinator)))
        end),
        receive {merge_called, _, _} -> error(merged_without_approval) after 100 -> ok end,
        ok = loom_merge_coordinator:approve(NewMergeCoordinator, Task#task.id, <<"alice">>),
        receive {merge_called, TaskId, _} -> ?assertEqual(Task#task.id, TaskId) after 1000 -> error(merge_not_called) end,
        wait_until(fun() -> project_status(ProjectId) =:= completed end),
        ?assertEqual(1, length(merges_for(Task#task.id))),
        stop_project(ProjectSup)
    end).

restart_preserves_a_failed_merge_for_retry_test() ->
    ProjectId = <<"merge-restart-failed">>,
    Task = task(ProjectId, <<"root">>, []),
    Options = #{merge_result => {error, {rebase_conflict, 1, "CONFLICT"}}, notify_merge => true},
    with_project(ProjectId, trusted, [Task], Options, fun(ProjectSup, Coordinator, MergeCoordinator) ->
        _ = complete_task(Coordinator, Task#task.id),
        receive {merge_called, _, _} -> ok after 1000 -> error(merge_not_called) end,
        wait_until(fun() -> maps:is_key(Task#task.id, maps:get(failed, loom_merge_coordinator:status(MergeCoordinator))) end),
        ?assertEqual(1, length(merges_for(Task#task.id))),
        {_NewCoordinator, NewMergeCoordinator} = restart_project(ProjectSup, Coordinator),
        %% A failed merge must not be auto-retried on restart -- it stays in
        %% `failed`, awaiting the same explicit retry it needed before.
        receive {merge_called, _, _} -> error(task_replayed) after 200 -> ok end,
        ?assert(maps:is_key(Task#task.id, maps:get(failed, loom_merge_coordinator:status(NewMergeCoordinator)))),
        ?assertEqual(ok, loom_merge_coordinator:retry(NewMergeCoordinator, Task#task.id)),
        receive {merge_called, TaskId, _} -> ?assertEqual(Task#task.id, TaskId) after 1000 -> error(merge_not_called) end,
        wait_until(fun() -> length(merges_for(Task#task.id)) =:= 2 end),
        stop_project(ProjectSup)
    end).

restart_unblocks_a_dependent_of_an_already_merged_task_test() ->
    ProjectId = <<"merge-restart-dependent">>,
    Root = task(ProjectId, <<"root">>, []),
    Dependent = task(ProjectId, <<"dependent">>, [Root#task.id]),
    with_project(ProjectId, trusted, [Root, Dependent], #{notify_merge => true},
        fun(ProjectSup, Coordinator, MergeCoordinator) ->
            _ = complete_task(Coordinator, Root#task.id),
            receive {merge_called, RootId, _} -> ?assertEqual(Root#task.id, RootId) after 1000 -> error(merge_not_called) end,
            wait_until(fun() -> maps:is_key(Root#task.id, maps:get(merged, loom_merge_coordinator:status(MergeCoordinator))) end),
            DependentPid = wait_for_task(Coordinator, Dependent#task.id),
            %% Root merging and the dependent unblocking both happen inside
            %% one synchronous call chain (merge_candidate -> mark_task_integrated
            %% -> evaluate_readiness), so in live operation there's no window
            %% where root is durably merged but the dependent hasn't noticed
            %% yet -- reproducing the crash this guards against (a restart
            %% landing in exactly that window) means simulating it directly:
            %% force the dependent back to waiting_dependencies in the store,
            %% as if its own readiness check hadn't run before the restart.
            wait_until(fun() -> (loom_code_task:get_task(DependentPid))#task.status =:= ready end),
            DependentTask = loom_code_task:get_task(DependentPid),
            ok = loom_code_store:put(tasks, DependentTask#task{status = waiting_dependencies}),
            {NewCoordinator, _NewMergeCoordinator} = restart_project(ProjectSup, Coordinator),
            %% If the root's already-completed merge were replayed (the bug
            %% the sibling replay test guards against), the dependent's
            %% unblocking below would be an accident of that replay rather
            %% than proof the `integrated` gate itself survived the restart.
            receive {merge_called, RootId2, _} -> error({unexpected_remerge, RootId2}) after 200 -> ok end,
            NewDependentPid = loom_code_project_coordinator:get_task_pid(NewCoordinator, Dependent#task.id),
            wait_until(fun() -> (loom_code_task:get_task(NewDependentPid))#task.status =:= ready end),
            ?assertEqual(1, length(merges_for(Root#task.id))),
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
    application:set_env(loom_code_store, backend, loom_code_store_ets),
    ok = loom_code_store:init(),
    Project = #project{id = ProjectId, requested_by = <<"merge-test">>, autonomy_level = Autonomy},
    Options = maps:merge(#{merge_enabled => true, merge_backend => ?MODULE, test_pid => self()}, ExtraOptions),
    {ok, ProjectSup} = loom_code_project_sup:start_link(Project, Tasks, Options),
    Coordinator = find_child(ProjectSup, loom_code_project_coordinator),
    MergeCoordinator = find_child(ProjectSup, loom_merge_coordinator),
    Test(ProjectSup, Coordinator, MergeCoordinator).

complete_task(Coordinator, TaskId) ->
    TaskPid = wait_for_task(Coordinator, TaskId),
    wait_until(fun() -> (loom_code_task:get_task(TaskPid))#task.status =:= ready end),
    ok = loom_code_task:start_running(TaskPid),
    ok = loom_code_task:complete_running(TaskPid, #{exit_status => 0}),
    ok = loom_code_task:validation_result(TaskPid, succeeded, #{status => succeeded}),
    ok = loom_code_task:review_result(TaskPid, accept, #{verdict => accept}),
    TaskPid.

project_status(ProjectId) ->
    {ok, Project} = loom_code_store:get(projects, ProjectId),
    Project#project.status.

merges_for(TaskId) ->
    loom_code_store:list_by(merges, fun(Merge) -> Merge#merge.task_id =:= TaskId end).

wait_for_task(Coordinator, TaskId) ->
    wait_until(fun() ->
        #{task_pids := Pids} = loom_code_project_coordinator:get_status(Coordinator),
        maps:is_key(TaskId, Pids)
    end),
    loom_code_project_coordinator:get_task_pid(Coordinator, TaskId).

find_child(Sup, Id) ->
    {Id, Pid, _, _} = lists:keyfind(Id, 1, supervisor:which_children(Sup)),
    Pid.

restart_project(Sup, OldCoordinator) ->
    Ref = monitor(process, OldCoordinator),
    exit(find_child(Sup, loom_acceptance_coordinator), kill),
    receive {'DOWN', Ref, process, OldCoordinator, _} -> ok after 2000 -> error(project_did_not_restart) end,
    wait_until(fun() -> case lists:keyfind(loom_code_project_coordinator, 1, supervisor:which_children(Sup)) of
        {_, Pid, _, _} when is_pid(Pid), Pid =/= OldCoordinator -> true;
        _ -> false
    end end),
    {find_child(Sup, loom_code_project_coordinator), find_child(Sup, loom_merge_coordinator)}.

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
