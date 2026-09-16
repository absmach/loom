-module(loom_notification_service_tests).

-include_lib("eunit/include/eunit.hrl").
-include("loom_code_store.hrl").

-export([notify/2]).

project_completion_delivers_full_report_test() ->
    ProjectId = <<"notification-completed">>,
    Objective = #objective_document{objective = <<"Ship the feature">>},
    Project = #project{
        id = ProjectId,
        objective_document = Objective,
        requested_by = <<"delivery-team">>,
        created_at = erlang:system_time(second) - 5
    },
    Task = #task{id = <<ProjectId/binary, "/root">>, project_id = ProjectId, title = <<"Root task">>},
    with_service(#{}, fun() ->
        {ok, ProjectSup} = loom_code_project_sup:start_link(Project, [Task]),
        Coordinator = find_child(ProjectSup, loom_code_project_coordinator),
        TaskPid = wait_for_task(Coordinator, Task#task.id),
        ok = loom_code_store:put(merges, #merge{
            id = loom_code_store:next_id("merge"),
            project_id = ProjectId,
            task_id = Task#task.id,
            source_branch = "loom/task-root",
            target_branch = "main",
            commit_sha = <<"abc123">>,
            status = completed,
            at = erlang:system_time(second)
        }),

        complete_task(TaskPid),
        Package = receive {notification, Value} -> Value after 1000 -> error(notification_timeout) end,

        ?assertEqual(project_completed, maps:get(type, Package)),
        ?assertEqual(<<"delivery-team">>, maps:get(recipient, Package)),
        Content = maps:get(content, Package),
        ?assertEqual(<<"Ship the feature">>, maps:get(objective_summary, Content)),
        [Merged] = maps:get(merged_branches, Content),
        ?assertEqual(<<"abc123">>, maps:get(commit_sha, Merged)),
        [TaskSummary] = maps:get(tasks, Content),
        ?assertEqual(completed, maps:get(status, TaskSummary)),
        wait_until(fun() -> notification_status(ProjectId) =:= delivered end),
        ?assertEqual(1, maps:get(delivered, loom_code_notification_service:status())),
        stop_project(ProjectSup)
    end).

task_escalation_delivers_notification_test() ->
    ProjectId = <<"notification-escalated">>,
    Project = #project{id = ProjectId, requested_by = <<"owners">>},
    Task = #task{
        id = <<ProjectId/binary, "/root">>,
        project_id = ProjectId,
        retry_policy = #{max_attempts => 1, attempts => 0}
    },
    with_service(#{}, fun() ->
        {ok, ProjectSup} = loom_code_project_sup:start_link(Project, [Task]),
        Coordinator = find_child(ProjectSup, loom_code_project_coordinator),
        TaskPid = wait_for_task(Coordinator, Task#task.id),
        wait_until(fun() -> (loom_code_task:get_task(TaskPid))#task.status =:= ready end),
        ok = loom_code_task:start_running(TaskPid),
        ok = loom_code_task:complete_running(TaskPid, #{}),
        ok = loom_code_task:validation_result(TaskPid, failed, #{reason => tests_failed}),

        Package = receive {notification, Value} -> Value after 1000 -> error(notification_timeout) end,
        ?assertEqual(escalated_for_human_review, maps:get(type, Package)),
        ?assertEqual(Task#task.id, maps:get(task_id, Package)),
        [Escalation] = maps:get(escalations, maps:get(content, Package)),
        ?assertEqual(false, maps:get(resolved, Escalation)),
        wait_until(fun() -> notification_status(ProjectId) =:= delivered end),
        stop_project(ProjectSup)
    end).

adapter_failure_is_persisted_and_audited_test() ->
    ProjectId = <<"notification-failed">>,
    Project = #project{id = ProjectId, requested_by = <<"owners">>},
    with_service(#{result => {error, unavailable}}, fun() ->
        ok = loom_code_store:put(projects, Project),
        ok = loom_code_notification_service:publish(project_completed, ProjectId, undefined),
        wait_until(fun() -> notification_status(ProjectId) =:= failed end),
        [Notification] = notifications_for(ProjectId),
        ?assertEqual(unavailable, maps:get(reason, Notification#notification.delivery)),
        Types = [Event#event.type || Event <- loom_code_store:list_events(ProjectId)],
        ?assert(lists:member(notification_failed, Types)),
        ?assertEqual(1, maps:get(failed, loom_code_notification_service:status()))
    end).

adapter_crash_is_contained_test() ->
    ProjectId = <<"notification-crashed">>,
    Project = #project{id = ProjectId, requested_by = <<"owners">>},
    with_service(#{crash => true}, fun() ->
        ok = loom_code_store:put(projects, Project),
        ok = loom_code_notification_service:publish(project_completed, ProjectId, undefined),
        wait_until(fun() -> notification_status(ProjectId) =:= failed end),
        [Notification] = notifications_for(ProjectId),
        ?assertMatch(
            {adapter_crashed, error, simulated_crash, _},
            maps:get(reason, Notification#notification.delivery)
        ),
        ?assert(is_process_alive(whereis(loom_code_notification_service)))
    end).

notify(Package, Options) ->
    case maps:get(crash, Options, false) of
        true -> error(simulated_crash);
        false ->
            maps:get(test_pid, Options) ! {notification, Package},
            maps:get(result, Options, {ok, #{adapter => test}})
    end.

with_service(AdapterOptions, Test) ->
    application:set_env(loom_code_store, backend, loom_code_store_ets),
    ok = loom_code_store:init(),
    {ok, Service} = loom_code_notification_service:start_link(#{
        adapter => ?MODULE,
        adapter_options => AdapterOptions#{test_pid => self()}
    }),
    try Test()
    after
        unlink(Service),
        ok = gen_server:stop(Service, shutdown, 5000)
    end.

complete_task(TaskPid) ->
    wait_until(fun() -> (loom_code_task:get_task(TaskPid))#task.status =:= ready end),
    ok = loom_code_task:start_running(TaskPid),
    ok = loom_code_task:complete_running(TaskPid, #{exit_status => 0}),
    ok = loom_code_task:validation_result(TaskPid, succeeded, #{}),
    ok = loom_code_task:review_result(TaskPid, accept, #{}).

notification_status(ProjectId) ->
    case notifications_for(ProjectId) of
        [Notification] -> Notification#notification.status;
        [] -> undefined
    end.

notifications_for(ProjectId) ->
    loom_code_store:list_by(notifications, fun(Notification) ->
        Notification#notification.project_id =:= ProjectId
    end).

wait_for_task(Coordinator, TaskId) ->
    wait_until(fun() ->
        #{task_pids := Pids} = loom_code_project_coordinator:get_status(Coordinator),
        maps:is_key(TaskId, Pids)
    end),
    loom_code_project_coordinator:get_task_pid(Coordinator, TaskId).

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
