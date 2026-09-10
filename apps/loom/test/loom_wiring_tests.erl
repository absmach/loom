-module(loom_wiring_tests).

-include_lib("eunit/include/eunit.hrl").
-include_lib("loom_store/include/loom_store.hrl").

-export([plan/2, merge/2, notify/2]).

top_level_api_and_supervision_flow_test() ->
    with_loom(fun(Sup) ->
        TopChildren = child_ids(Sup),
        ?assertEqual(
            lists:sort([loom_context, loom_capacity_manager, loom_notification_service, loom_planner, loom_project_sup_sup]),
            lists:sort(TopChildren)
        ),

        {ok, #{project_id := ProjectId, task_count := 1}} = loom_api:submit(objective_document()),
        {ok, ProjectSup} = loom_project_sup_sup:project_pid(ProjectId),
        ?assertEqual(
            lists:sort([
                loom_task_sup,
                loom_repo_manager,
                loom_worker_sup,
                loom_project_coordinator,
                loom_scheduler,
                loom_review_coordinator,
                loom_merge_coordinator,
                loom_question_coordinator,
                loom_repair_coordinator
            ]),
            lists:sort(child_ids(ProjectSup))
        ),

        Coordinator = find_child(ProjectSup, loom_project_coordinator),
        TaskId = <<ProjectId/binary, "/root">>,
        TaskPid = wait_for_task(Coordinator, TaskId),
        complete_task(TaskPid),
        MergeCoordinator = find_child(ProjectSup, loom_merge_coordinator),
        wait_until(fun() ->
            maps:is_key(TaskId, maps:get(pending_approval, loom_merge_coordinator:status(MergeCoordinator)))
        end),

        {ok, BeforeApproval} = loom_api:status(ProjectId),
        ?assertEqual(active, maps:get(status, maps:get(project, BeforeApproval))),
        [TaskStatus] = maps:get(tasks, BeforeApproval),
        ?assertEqual(completed, maps:get(status, TaskStatus)),
        ?assertEqual([approve], maps:get(available_actions, TaskStatus)),
        {ok, TaskDetail} = loom_api:task(TaskId),
        ?assertEqual([approve], maps:get(available_actions, maps:get(task, TaskDetail))),
        {ok, Overview} = loom_api:overview(),
        ?assert(lists:any(fun(Item) ->
            maps:get(type, Item) =:= merge_approval andalso maps:get(task_id, Item) =:= TaskId
        end, maps:get(attention, Overview))),

        {ok, #{approved_by := <<"alice">>}} = loom_api:approve(TaskId, <<"alice">>),
        wait_until(fun() ->
            {ok, Status} = loom_api:status(ProjectId),
            maps:get(status, maps:get(project, Status)) =:= completed
        end),
        receive
            {notification, #{type := project_completed, project_id := ProjectId}} -> ok
        after 1000 -> error(notification_timeout)
        end,

        {ok, FinalStatus} = loom_api:status(ProjectId),
        [Merge] = maps:get(merges, FinalStatus),
        ?assertEqual(<<"alice">>, maps:get(approved_by, Merge)),
        {ok, Projects} = loom_api:projects(),
        ?assert(lists:any(fun(Project) -> maps:get(id, Project) =:= ProjectId end, Projects))
    end).

intake_api_preserves_supervised_merge_gate_test() ->
    with_loom(fun(_Sup) ->
        Markdown = binary:replace(objective_document(), <<"Assemble Loom.">>, <<"Clarify intake.">>),
        {ok, #{intake_id := Id, status := awaiting_clarification}} = loom_api:submit(Markdown),
        {ok, Listed} = loom_api:intakes(),
        ?assert(lists:any(fun(I) -> maps:get(intake_id, I) =:= Id end, Listed)),
        {ok, #{round := 1}} = loom_api:intake(Id),
        {ok, #{status := submitted, project_id := ProjectId}} =
            loom_api:answer_intake(Id, 1, <<"Use the existing policy">>, <<"alice">>),
        {ok, ProjectSup} = loom_project_sup_sup:project_pid(ProjectId),
        Coordinator = find_child(ProjectSup, loom_project_coordinator),
        TaskId = <<ProjectId/binary, "/root">>,
        TaskPid = wait_for_task(Coordinator, TaskId),
        complete_task(TaskPid),
        MergeCoordinator = find_child(ProjectSup, loom_merge_coordinator),
        wait_until(fun() -> maps:is_key(TaskId, maps:get(pending_approval, loom_merge_coordinator:status(MergeCoordinator))) end),
        {ok, Status} = loom_api:status(ProjectId),
        ?assertEqual(supervised, maps:get(autonomy_level, maps:get(project, Status))),
        ?assertEqual([], maps:get(merges, Status)),
        [Task] = maps:get(tasks, Status),
        ?assertEqual([approve], maps:get(available_actions, Task))
    end).

api_reports_missing_entities_test() ->
    with_loom(fun(_Sup) ->
        ?assertEqual({error, project_not_found}, loom_api:status(<<"missing-project">>)),
        ?assertEqual({error, task_not_found}, loom_api:approve(<<"missing-task">>, <<"alice">>)),
        ?assertEqual({error, task_not_found}, loom_api:task(<<"missing-task">>)),
        ?assertEqual({error, task_not_found}, loom_api:cancel(<<"missing-task">>, <<"alice">>, <<"stop">>)),
        ?assertEqual({error, task_not_found}, loom_api:resolve(<<"missing-task">>, retry, <<"alice">>))
    end).

api_resolves_escalated_task_test() ->
    with_loom(fun(_Sup) ->
        {ok, #{project_id := ProjectId}} = loom_api:submit(objective_document()),
        {ok, ProjectSup} = loom_project_sup_sup:project_pid(ProjectId),
        Coordinator = find_child(ProjectSup, loom_project_coordinator),
        TaskId = <<ProjectId/binary, "/root">>,
        TaskPid = wait_for_task(Coordinator, TaskId),
        exhaust_retries(TaskPid, 3),
        %% Wait for state_enter to persist escalation before querying the API.
        wait_until(fun() ->
            (loom_task:get_task(TaskPid))#task.status =:= escalated_for_human_review
        end),
        {ok, Detail} = loom_api:task(TaskId),
        ?assertEqual([retry, abandon], maps:get(available_actions, maps:get(task, Detail))),
        {ok, #{resolution := retry, resolved_by := <<"alice">>}} = loom_api:resolve(TaskId, retry, <<"alice">>),
        wait_until(fun() -> (loom_task:get_task(TaskPid))#task.status =:= ready end),
        Events = loom_store:list_events(ProjectId),
        ?assert(lists:any(fun(Event) -> Event#event.type =:= escalation_resolved end, Events))
    end).

plan(#{objective := <<"Clarify intake.">>, clarifications := []}, _Options) ->
    {ok, #{tasks => [], clarification => #{question => <<"Which policy applies?">>, reason => <<"Policy is unspecified">>}}};
plan(_Objective, _Options) ->
    {ok, #{tasks => [#{
        id => <<"root">>,
        title => <<"Root task">>,
        description => <<"Exercise the assembled control plane">>,
        acceptance_criteria => [<<"The flow completes">>],
        dependencies => [],
        expected_files => []
    }]}}.

merge(_Task, _Options) ->
    {ok, #{commit_sha => <<"assembled-sha">>}}.

notify(Package, Options) ->
    maps:get(test_pid, Options) ! {notification, Package},
    {ok, #{adapter => test}}.

with_loom(Test) ->
    application:set_env(loom_store, backend, loom_store_ets),
    ok = loom_store:init(),
    stop_runtime(),
    PreviousPlanner = application:get_env(loom, planner),
    PreviousCapacity = application:get_env(loom, capacity),
    PreviousNotification = application:get_env(loom, notification),
    application:set_env(loom, capacity, #{max_workers => 2}),
    application:set_env(loom, notification, #{
        adapter => ?MODULE,
        adapter_options => #{test_pid => self()}
    }),
    application:set_env(loom, planner, #{
        adapter => ?MODULE,
        project_options => #{merge_enabled => true, merge_backend => ?MODULE}
    }),
    {ok, Sup} = loom_sup:start_link(),
    try Test(Sup)
    after
        unlink(Sup),
        ok = gen_server:stop(Sup, shutdown, 5000),
        restore_env(planner, PreviousPlanner),
        restore_env(capacity, PreviousCapacity),
        restore_env(notification, PreviousNotification)
    end.

complete_task(TaskPid) ->
    wait_until(fun() -> (loom_task:get_task(TaskPid))#task.status =:= ready end),
    ok = loom_task:start_running(TaskPid),
    ok = loom_task:complete_running(TaskPid, #{exit_status => 0}),
    ok = loom_task:validation_result(TaskPid, succeeded, #{}),
    ok = loom_task:review_result(TaskPid, accept, #{}).

exhaust_retries(_TaskPid, 0) -> ok;
exhaust_retries(TaskPid, Remaining) ->
    wait_until(fun() -> (loom_task:get_task(TaskPid))#task.status =:= ready end),
    ok = loom_task:start_running(TaskPid),
    ok = loom_task:complete_running(TaskPid, #{exit_status => 0}),
    ok = loom_task:validation_result(TaskPid, failed, #{reason => forced_failure}),
    exhaust_retries(TaskPid, Remaining - 1).

wait_for_task(Coordinator, TaskId) ->
    wait_until(fun() ->
        #{task_pids := Pids} = loom_project_coordinator:get_status(Coordinator),
        maps:is_key(TaskId, Pids)
    end),
    loom_project_coordinator:get_task_pid(Coordinator, TaskId).

child_ids(Sup) ->
    [Id || {Id, _Pid, _Type, _Modules} <- supervisor:which_children(Sup)].

find_child(Sup, Id) ->
    {Id, Pid, _, _} = lists:keyfind(Id, 1, supervisor:which_children(Sup)),
    Pid.

stop_runtime() ->
    lists:foreach(fun stop_registered/1, [
        loom_sup,
        loom_planner,
        loom_project_sup_sup,
        loom_notification_service,
        loom_capacity_manager
    ]).

stop_registered(Name) ->
    case whereis(Name) of
        undefined -> ok;
        Pid ->
            unlink(Pid),
            _ = try gen_server:stop(Pid, shutdown, 5000) catch _:_ -> ok end,
            ok
    end.

restore_env(Key, undefined) -> application:unset_env(loom, Key);
restore_env(Key, {ok, Value}) -> application:set_env(loom, Key, Value).

objective_document() ->
    <<"## Objective\nAssemble Loom.\n\n"
      "## Acceptance Criteria\n- The API works.\n\n"
      "## Constraints\n- Erlang/OTP.\n\n"
      "## Non-Goals\n- External deployment.\n\n"
      "## Requested By\nplatform-team\n\n"
      "## Autonomy Level\nsupervised\n">>.

wait_until(Fun) -> wait_until(Fun, 200).
wait_until(_Fun, 0) -> erlang:error(wait_until_timeout);
wait_until(Fun, Attempts) ->
    case Fun() of
        true -> ok;
        false -> timer:sleep(10), wait_until(Fun, Attempts - 1)
    end.
