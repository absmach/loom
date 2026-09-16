%% Boot-time reconciliation: reconstructing project supervisors from
%% pre-existing store records, as opposed to loom_wiring_tests.erl's fresh
%% submission flow.
-module(loom_project_sup_sup_tests).

-include_lib("eunit/include/eunit.hrl").
-include("loom_code_store.hrl").

reconciles_a_non_terminal_project_with_no_open_tasks_as_active_test() ->
    with_loom(fun() ->
        Project = seed_project(<<"proj-boot-active">>, active, #{status => disabled, round => 0, history => []}),
        ok = loom_code_project_sup_sup:reconcile_from_store(#{}),
        {ok, Sup} = loom_code_project_sup_sup:project_pid(Project#project.id),
        ?assert(is_pid(Sup)),
        {ok, Stored} = loom_code_store:get(projects, Project#project.id),
        %% Nothing was in flight (no stored tasks), so reconciliation trivially
        %% succeeds: the project simply resumes as active, same as it left off.
        ?assertEqual(active, Stored#project.status)
    end).

reconciles_a_running_task_with_no_worktree_as_escalated_test() ->
    with_loom(fun() ->
        Project = seed_project(<<"proj-boot-running">>, active, #{status => disabled, round => 0, history => []}),
        Task = #task{id = <<"proj-boot-running/task">>, project_id = Project#project.id, status = running},
        ok = loom_code_store:put(tasks, Task),
        ok = loom_code_project_sup_sup:reconcile_from_store(#{}),
        {ok, Sup} = loom_code_project_sup_sup:project_pid(Project#project.id),
        {ok, Stored} = loom_code_store:get(projects, Project#project.id),
        ?assertEqual(active, Stored#project.status),
        wait_until(fun() ->
            Coordinator = find_child(Sup, loom_code_project_coordinator),
            #{task_status := Statuses} = loom_code_project_coordinator:get_status(Coordinator),
            maps:get(Task#task.id, Statuses, undefined) =:= escalated_for_human_review
        end)
    end).

does_not_reconcile_a_genuinely_completed_project_test() ->
    with_loom(fun() ->
        Project = seed_project(<<"proj-boot-completed">>, completed, #{status => disabled, round => 0, history => []}),
        ok = loom_code_project_sup_sup:reconcile_from_store(#{}),
        ?assertEqual({error, not_found}, loom_code_project_sup_sup:project_pid(Project#project.id))
    end).

does_not_reconcile_a_genuinely_failed_project_test() ->
    with_loom(fun() ->
        Project = seed_project(<<"proj-boot-failed">>, failed, #{status => disabled, round => 0, history => []}),
        ok = loom_code_project_sup_sup:reconcile_from_store(#{}),
        ?assertEqual({error, not_found}, loom_code_project_sup_sup:project_pid(Project#project.id))
    end).

reconciles_a_failed_project_still_awaiting_operator_resolution_test() ->
    with_loom(fun() ->
        %% Simulates a project already interrupted by an earlier restart,
        %% whose operator hasn't resolved it before a second restart: it
        %% must still be reachable for resolve_acceptance/retry, not just on
        %% the one boot immediately after the original interruption.
        Acceptance = #{status => interrupted, reason => acceptance_restart_requires_reconciliation,
                       round => 1, history => []},
        Project = seed_project(<<"proj-boot-still-interrupted">>, failed, Acceptance),
        ok = loom_code_project_sup_sup:reconcile_from_store(#{}),
        {ok, Sup} = loom_code_project_sup_sup:project_pid(Project#project.id),
        ?assert(is_pid(Sup))
    end).

seed_project(Id, Status, Acceptance) ->
    Project = #project{id = Id, requested_by = <<"team">>, status = Status, acceptance = Acceptance},
    ok = loom_code_store:put(projects, Project),
    Project.

with_loom(Test) ->
    application:set_env(loom_code_store, backend, loom_code_store_ets),
    ok = loom_code_store:init(),
    stop_runtime(),
    PreviousPlanner = application:get_env(loom_code, planner),
    PreviousCapacity = application:get_env(loom_code, capacity),
    PreviousNotification = application:get_env(loom_code, notification),
    application:set_env(loom_code, capacity, #{max_workers => 2}),
    application:set_env(loom_code, notification, #{adapter => loom_code_notification_adapter_log, adapter_options => #{}}),
    application:set_env(loom_code, planner, #{adapter => loom_planner_adapter_claude}),
    {ok, Sup} = loom_code_sup:start_link(),
    try Test()
    after
        unlink(Sup),
        ok = gen_server:stop(Sup, shutdown, 5000),
        restore_env(planner, PreviousPlanner),
        restore_env(capacity, PreviousCapacity),
        restore_env(notification, PreviousNotification)
    end.

stop_runtime() ->
    lists:foreach(fun stop_registered/1, [
        loom_code_sup,
        loom_planner,
        loom_code_project_sup_sup,
        loom_code_notification_service,
        loom_code_capacity_manager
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
restore_env(Key, {ok, Value}) -> application:set_env(loom_code, Key, Value).

find_child(Sup, Id) ->
    {Id, Pid, _, _} = lists:keyfind(Id, 1, supervisor:which_children(Sup)),
    Pid.

wait_until(Fun) -> wait_until(Fun, 200).
wait_until(_Fun, 0) -> erlang:error(wait_until_timeout);
wait_until(Fun, Attempts) ->
    case Fun() of
        true -> ok;
        false -> timer:sleep(10), wait_until(Fun, Attempts - 1)
    end.
