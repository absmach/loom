-module(loom_wiring_tests).

-include_lib("eunit/include/eunit.hrl").
-include("loom_code_store.hrl").

-export([plan/2, merge/2, notify/2]).

top_level_api_and_supervision_flow_test() ->
    with_loom(fun(Sup) ->
        TopChildren = child_ids(Sup),
        ?assertEqual(
            lists:sort([loom_context, loom_code_capacity_manager, loom_code_notification_service, loom_planner, loom_code_project_sup_sup]),
            lists:sort(TopChildren)
        ),

        {ok, #{project_id := ProjectId, task_count := 1}} = loom_code_api:submit(objective_document()),
        {ok, ProjectSup} = loom_code_project_sup_sup:project_pid(ProjectId),
        ?assertEqual(
            lists:sort([
                loom_code_task_sup,
                loom_repo_manager,
                loom_worker_sup,
                loom_job_sup,
                loom_code_project_coordinator,
                loom_code_scheduler,
                loom_review_coordinator,
                loom_merge_coordinator,
                loom_question_coordinator,
                loom_repair_coordinator,
                loom_acceptance_coordinator
            ]),
            lists:sort(child_ids(ProjectSup))
        ),

        Coordinator = find_child(ProjectSup, loom_code_project_coordinator),
        TaskId = <<ProjectId/binary, "/root">>,
        TaskPid = wait_for_task(Coordinator, TaskId),
        complete_task(TaskPid),
        MergeCoordinator = find_child(ProjectSup, loom_merge_coordinator),
        wait_until(fun() ->
            maps:is_key(TaskId, maps:get(pending_approval, loom_merge_coordinator:status(MergeCoordinator)))
        end),

        {ok, BeforeApproval} = loom_code_api:status(ProjectId),
        ?assertEqual(active, maps:get(status, maps:get(project, BeforeApproval))),
        [TaskStatus] = maps:get(tasks, BeforeApproval),
        ?assertEqual(completed, maps:get(status, TaskStatus)),
        ?assertEqual([approve], maps:get(available_actions, TaskStatus)),
        {ok, TaskDetail} = loom_code_api:task(TaskId),
        ?assertEqual([approve], maps:get(available_actions, maps:get(task, TaskDetail))),
        {ok, Overview} = loom_code_api:overview(),
        ?assert(lists:any(fun(Item) ->
            maps:get(type, Item) =:= merge_approval andalso maps:get(task_id, Item) =:= TaskId
        end, maps:get(attention, Overview))),

        {ok, #{approved_by := <<"alice">>}} = loom_code_api:approve(TaskId, <<"alice">>),
        wait_until(fun() ->
            {ok, Status} = loom_code_api:status(ProjectId),
            maps:get(status, maps:get(project, Status)) =:= completed
        end),
        receive
            {notification, #{type := project_completed, project_id := ProjectId}} -> ok
        after 1000 -> error(notification_timeout)
        end,

        {ok, FinalStatus} = loom_code_api:status(ProjectId),
        [Merge] = maps:get(merges, FinalStatus),
        ?assertEqual(<<"alice">>, maps:get(approved_by, Merge)),
        {ok, Projects} = loom_code_api:projects(),
        ?assert(lists:any(fun(Project) -> maps:get(id, Project) =:= ProjectId end, Projects))
    end).

intake_api_preserves_supervised_merge_gate_test() ->
    with_loom(fun(_Sup) ->
        Markdown = binary:replace(objective_document(), <<"Assemble Loom.">>, <<"Clarify intake.">>),
        {ok, #{intake_id := Id, status := awaiting_clarification}} = loom_code_api:submit(Markdown),
        {ok, Listed} = loom_code_api:intakes(),
        ?assert(lists:any(fun(I) -> maps:get(intake_id, I) =:= Id end, Listed)),
        {ok, #{round := 1}} = loom_code_api:intake(Id),
        {ok, #{status := submitted, project_id := ProjectId}} =
            loom_code_api:answer_intake(Id, 1, <<"Use the existing policy">>, <<"alice">>),
        {ok, ProjectSup} = loom_code_project_sup_sup:project_pid(ProjectId),
        Coordinator = find_child(ProjectSup, loom_code_project_coordinator),
        TaskId = <<ProjectId/binary, "/root">>,
        TaskPid = wait_for_task(Coordinator, TaskId),
        complete_task(TaskPid),
        MergeCoordinator = find_child(ProjectSup, loom_merge_coordinator),
        wait_until(fun() -> maps:is_key(TaskId, maps:get(pending_approval, loom_merge_coordinator:status(MergeCoordinator))) end),
        {ok, Status} = loom_code_api:status(ProjectId),
        ?assertEqual(supervised, maps:get(autonomy_level, maps:get(project, Status))),
        ?assertEqual([], maps:get(merges, Status)),
        [Task] = maps:get(tasks, Status),
        ?assertEqual([approve], maps:get(available_actions, Task))
    end).

api_reports_missing_entities_test() ->
    with_loom(fun(_Sup) ->
        ?assertEqual({error, project_not_found}, loom_code_api:status(<<"missing-project">>)),
        ?assertEqual({error, task_not_found}, loom_code_api:approve(<<"missing-task">>, <<"alice">>)),
        ?assertEqual({error, task_not_found}, loom_code_api:task(<<"missing-task">>)),
        ?assertEqual({error, task_not_found}, loom_code_api:cancel(<<"missing-task">>, <<"alice">>, <<"stop">>)),
        ?assertEqual({error, task_not_found}, loom_code_api:resolve(<<"missing-task">>, retry, <<"alice">>)),
        ?assertEqual({error, project_not_found}, loom_code_api:acceptance(<<"missing-project">>)),
        ?assertEqual({error, project_not_found},
                     loom_code_api:resolve_acceptance(<<"missing-project">>, 1, retry, <<"alice">>)),
        lists:foreach(fun({Round, Action, Actor}) ->
            ?assertEqual({error, invalid_acceptance_resolution},
                         loom_code_api:resolve_acceptance(<<"missing-project">>, Round, Action, Actor))
        end, [{0, retry, <<"alice">>}, {-1, retry, <<"alice">>}, {<<"1">>, retry, <<"alice">>},
              {1, approve, <<"alice">>}, {1, retry, <<>>}, {1, retry, binary:copy(<<"a">>, 257)}])
    end).

api_exposes_project_acceptance_attention_and_bounded_resolutions_test() ->
    with_acceptance_project(fun(ProjectId, TaskPid) ->
        {ok, #{project_status := active, available_actions := []}} = loom_code_api:acceptance(ProjectId),
        complete_task(TaskPid), FirstJob = acceptance_job(),
        {ok, #{project_status := evaluating, available_actions := [abandon],
               acceptance := #{round := 1}}} = loom_code_api:acceptance(ProjectId),
        FirstJob ! {acceptance_continue, operator}, await_project_status(ProjectId, escalated_for_human_review),
        {ok, #{available_actions := [retry, abandon], acceptance := #{round := 1}}} = loom_code_api:acceptance(ProjectId),
        {ok, Status} = loom_code_api:status(ProjectId),
        [Attention] = maps:get(attention, Status),
        ?assertEqual(objective_acceptance, maps:get(type, Attention)),
        ?assertEqual(ProjectId, maps:get(project_id, Attention)),
        ?assertNot(maps:is_key(task_id, Attention)),
        ?assertEqual([retry, abandon], maps:get(actions, Attention)),
        ?assertEqual([retry, abandon], maps:get(available_actions, maps:get(project, Status))),
        {ok, Overview} = loom_code_api:overview(),
        ?assert(lists:member(Attention, maps:get(attention, Overview))),
        receive
            {notification, #{type := objective_acceptance_escalated, project_id := ProjectId}} -> ok
        after 1000 -> error(acceptance_notification_timeout)
        end,
        ?assertEqual({error, stale_acceptance_round}, loom_code_api:resolve_acceptance(ProjectId, 2, retry, <<"alice">>)),
        {ok, #{project_status := evaluating, acceptance := #{round := 2}}} =
            loom_code_api:resolve_acceptance(ProjectId, 1, retry, <<"alice">>),
        NextJob = acceptance_job(),
        ?assertEqual({error, stale_acceptance_round}, loom_code_api:resolve_acceptance(ProjectId, 1, abandon, <<"alice">>)),
        NextJob ! {acceptance_continue, operator}, await_project_status(ProjectId, escalated_for_human_review),
        {ok, #{available_actions := [abandon]}} = loom_code_api:acceptance(ProjectId),
        ?assertEqual({error, acceptance_round_limit}, loom_code_api:resolve_acceptance(ProjectId, 2, retry, <<"alice">>)),
        {ok, #{project_status := failed, available_actions := [], acceptance := #{status := abandoned}}} =
            loom_code_api:resolve_acceptance(ProjectId, 2, abandon, <<"alice">>),
        {ok, Failed} = loom_code_api:status(ProjectId), ?assertEqual([], maps:get(attention, Failed)),
        ?assertEqual({error, stale_acceptance_round}, loom_code_api:resolve_acceptance(ProjectId, 2, retry, <<"alice">>))
    end).

api_abandons_running_acceptance_test() ->
    with_acceptance_project(fun(ProjectId, TaskPid) ->
        complete_task(TaskPid), Job = acceptance_job(), Ref = monitor(process, Job),
        {ok, #{project_status := failed, available_actions := [], acceptance := #{status := abandoned}}} =
            loom_code_api:resolve_acceptance(ProjectId, 1, abandon, <<"alice">>),
        receive {'DOWN', Ref, process, Job, _} -> ok after 1000 -> error(assessor_leaked) end,
        wait_until(fun() -> map_size(maps:get(active, loom_code_capacity_manager:status())) =:= 0 end)
    end).

api_restarted_acceptance_project_resumes_normally_test() ->
    with_acceptance_project(fun(ProjectId, TaskPid) ->
        wait_until(fun() -> (loom_code_task:get_task(TaskPid))#task.status =:= ready end),
        Task = loom_code_task:get_task(TaskPid),
        {ok, #{task := #{available_actions := [cancel]}}} = loom_code_api:task(Task#task.id),
        {ok, Sup} = loom_code_project_sup_sup:project_pid(ProjectId),
        Ref = monitor(process, TaskPid), exit(find_child(Sup, loom_acceptance_coordinator), kill),
        receive {'DOWN', Ref, process, TaskPid, _} -> ok after 2000 -> error(task_not_restarted) end,
        %% A restart of an acceptance-enabled project that hasn't started an
        %% assessment round resumes normally now, instead of halting: the old
        %% carve-out treated every acceptance-enabled project as interrupted
        %% on any restart, not just one genuinely mid-round.
        wait_until(fun() ->
            {ok, S} = loom_code_api:status(ProjectId), maps:get(status, maps:get(project, S)) =:= active end),
        {ok, Status} = loom_code_api:status(ProjectId),
        [StoredTask] = maps:get(tasks, Status),
        ?assertEqual(ready, maps:get(status, StoredTask)),
        ?assertEqual([cancel], maps:get(available_actions, StoredTask)),
        {ok, #{task := Detail}} = loom_code_api:task(Task#task.id),
        ?assertEqual([cancel], maps:get(available_actions, Detail)),
        ?assertEqual([], maps:get(attention, Status)),
        {ok, Overview} = loom_code_api:overview(),
        ?assertEqual([], [A || A <- maps:get(attention, Overview), maps:get(project_id, A) =:= ProjectId]),
        ?assertEqual({ok, Task}, loom_code_store:get(tasks, Task#task.id))
    end).

api_surfaces_reconciliation_required_for_interrupted_project_test() ->
    with_acceptance_project(fun(ProjectId, TaskPid) ->
        wait_until(fun() -> (loom_code_task:get_task(TaskPid))#task.status =:= ready end),
        Task = loom_code_task:get_task(TaskPid),
        {ok, Project} = loom_code_store:get(projects, ProjectId),
        %% This is the fallback halt-and-preserve outcome reconciliation
        %% itself takes if it fails (a store error, a corrupt record) -- not
        %% reachable by simply restarting a healthy project (see the resume
        %% test above), so it's seeded directly here to exercise the API's
        %% own reconciliation_required surface.
        Interrupted = Project#project{status = failed,
            acceptance = (Project#project.acceptance)#{status => interrupted,
                reason => project_restart_requires_reconciliation}},
        ok = loom_code_store:put(projects, Interrupted),
        {ok, Status} = loom_code_api:status(ProjectId),
        [StoredTask] = maps:get(tasks, Status),
        ?assertEqual(ready, maps:get(status, StoredTask)),
        ?assertEqual([], maps:get(available_actions, StoredTask)),
        ?assertEqual(#{kind => reconciliation_required}, maps:get(waiting_reason, StoredTask)),
        {ok, #{task := Detail}} = loom_code_api:task(Task#task.id),
        ?assertEqual([], maps:get(available_actions, Detail)),
        ?assertEqual(#{kind => reconciliation_required}, maps:get(waiting_reason, Detail)),
        [Attention] = maps:get(attention, Status),
        ?assertEqual(objective_acceptance, maps:get(type, Attention)),
        ?assertEqual(ProjectId, maps:get(project_id, Attention)),
        ?assertNot(maps:is_key(task_id, Attention)),
        ?assertEqual([], maps:get(actions, Attention)),
        {ok, Overview} = loom_code_api:overview(),
        ?assert(lists:member(Attention, maps:get(attention, Overview)))
    end).

api_resolves_escalated_task_test() ->
    with_loom(fun(_Sup) ->
        {ok, #{project_id := ProjectId}} = loom_code_api:submit(objective_document()),
        {ok, ProjectSup} = loom_code_project_sup_sup:project_pid(ProjectId),
        Coordinator = find_child(ProjectSup, loom_code_project_coordinator),
        TaskId = <<ProjectId/binary, "/root">>,
        TaskPid = wait_for_task(Coordinator, TaskId),
        exhaust_retries(TaskPid, 3),
        %% Wait for state_enter to persist escalation before querying the API.
        wait_until(fun() ->
            (loom_code_task:get_task(TaskPid))#task.status =:= escalated_for_human_review
        end),
        {ok, Detail} = loom_code_api:task(TaskId),
        ?assertEqual([retry, abandon], maps:get(available_actions, maps:get(task, Detail))),
        {ok, #{resolution := retry, resolved_by := <<"alice">>}} = loom_code_api:resolve(TaskId, retry, <<"alice">>),
        wait_until(fun() -> (loom_code_task:get_task(TaskPid))#task.status =:= ready end),
        Events = loom_code_store:list_events(ProjectId),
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

with_acceptance_project(Test) ->
    with_loom(fun(_) -> loom_repository_context_tests:with_repo(fun(Repo) ->
        Id = loom_code_store:next_id("acceptance-api"), TaskId = <<Id/binary, "/root">>,
        Project = #project{id = Id, requested_by = <<"alice">>, autonomy_level = trusted,
            objective_document = #objective_document{objective = <<"Verify original behavior">>,
                acceptance_criteria = [<<"The original behavior works">>]}},
        Task = #task{id = TaskId, project_id = Id, title = <<"Implementation">>,
            description = <<"Implement the original behavior">>, acceptance_criteria = [<<"The task passes">>],
            requested_by = <<"alice">>, autonomy_level = trusted},
        {ok, Sup} = loom_code_project_sup_sup:start_project(Project, [Task], #{
            repo_path => Repo, target_branch => "main", merge_enabled => true, merge_backend => ?MODULE,
            acceptance_planner => #{adapter => loom_acceptance_tests, max_rounds => 2,
                adapter_options => #{observer => self(), block => true}}}),
        C = find_child(Sup, loom_code_project_coordinator),
        Test(Id, wait_for_task(C, TaskId))
    end) end).

acceptance_job() -> receive {assessor_blocked, Job, _Package} -> Job after 1000 -> error(no_assessor) end.
await_project_status(Id, Expected) -> wait_until(fun() ->
    {ok, Status} = loom_code_api:acceptance(Id), maps:get(project_status, Status) =:= Expected end).

with_loom(Test) ->
    application:set_env(loom_code_store, backend, loom_code_store_ets),
    ok = loom_code_store:init(),
    stop_runtime(),
    PreviousPlanner = application:get_env(loom_code, planner),
    PreviousCapacity = application:get_env(loom_code, capacity),
    PreviousNotification = application:get_env(loom_code, notification),
    application:set_env(loom_code, capacity, #{max_workers => 2}),
    application:set_env(loom_code, notification, #{
        adapter => ?MODULE,
        adapter_options => #{test_pid => self()}
    }),
    application:set_env(loom_code, planner, #{
        adapter => ?MODULE,
        project_options => #{merge_enabled => true, merge_backend => ?MODULE}
    }),
    {ok, Sup} = loom_code_sup:start_link(),
    try Test(Sup)
    after
        unlink(Sup),
        ok = gen_server:stop(Sup, shutdown, 5000),
        restore_env(planner, PreviousPlanner),
        restore_env(capacity, PreviousCapacity),
        restore_env(notification, PreviousNotification)
    end.

complete_task(TaskPid) ->
    wait_until(fun() -> (loom_code_task:get_task(TaskPid))#task.status =:= ready end),
    ok = loom_code_task:start_running(TaskPid),
    ok = loom_code_task:complete_running(TaskPid, #{exit_status => 0}),
    ok = loom_code_task:validation_result(TaskPid, succeeded, #{}),
    ok = loom_code_task:review_result(TaskPid, accept, #{}).

exhaust_retries(_TaskPid, 0) -> ok;
exhaust_retries(TaskPid, Remaining) ->
    wait_until(fun() -> (loom_code_task:get_task(TaskPid))#task.status =:= ready end),
    ok = loom_code_task:start_running(TaskPid),
    ok = loom_code_task:complete_running(TaskPid, #{exit_status => 0}),
    ok = loom_code_task:validation_result(TaskPid, failed, #{reason => forced_failure}),
    exhaust_retries(TaskPid, Remaining - 1).

wait_for_task(Coordinator, TaskId) ->
    wait_until(fun() ->
        #{task_pids := Pids} = loom_code_project_coordinator:get_status(Coordinator),
        maps:is_key(TaskId, Pids)
    end),
    loom_code_project_coordinator:get_task_pid(Coordinator, TaskId).

child_ids(Sup) ->
    [Id || {Id, _Pid, _Type, _Modules} <- supervisor:which_children(Sup)].

find_child(Sup, Id) ->
    {Id, Pid, _, _} = lists:keyfind(Id, 1, supervisor:which_children(Sup)),
    Pid.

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
