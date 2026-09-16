-module(loom_repair_tests).
-include_lib("eunit/include/eunit.hrl").
-include("loom_code_store.hrl").
-export([replan/2, run/2, review/2, merge/2]).

%% Fake adapters only: no external model or worker commands.
automatic_execution_repair_and_followups_test() ->
    with_project(#{scheduler_enabled => true, validation_enabled => true, review_enabled => true,
                   merge_enabled => true, autonomy => trusted}, #{result => plan([followup()])}, fun(C, Sup, A, B) ->
        wait(fun() -> (maps:get(project, loom_code_project_coordinator:get_status(C)))#project.status =:= completed end),
        AT = task(C, A), BT = task(C, B),
        ?assertEqual(2, length(AT#task.execution_history)),
        ?assertMatch([{failed, _}, _], AT#task.execution_history),
        ?assertEqual(<<"Repair the parser without changing its contract">>, AT#task.repair_instructions),
        ?assertEqual([<<"Existing contract passes">>], AT#task.acceptance_criteria),
        ?assertEqual(1, length(AT#task.validation_history)),
        [AddedId] = maps:get(added_tasks, lists:last(AT#task.repair_history)),
        ?assertEqual([AddedId], BT#task.dependencies),
        Added = task(C, AddedId),
        ?assertEqual([A], Added#task.dependencies),
        ?assertEqual(completed, Added#task.status),
        ?assertEqual(trusted, Added#task.autonomy_level),
        #{merged := Merged, expected := Expected} = loom_merge_coordinator:status(child(Sup, loom_merge_coordinator)),
        ?assertEqual(3, map_size(Merged)), ?assertEqual(3, length(Expected)),
        #{active := Active, queued := Queued, costs := Costs} = loom_code_capacity_manager:status(),
        ?assertEqual(0, map_size(Active)), ?assertEqual(0, Queued),
        ?assertEqual(0.25, maps:get(AT#task.project_id, Costs)),
        receive {planner_package, Package} ->
            ?assertMatch([_], maps:get(execution_history, Package)),
            ?assert(maps:is_key(baseline_revision, maps:get(repository_context, Package)))
        after 1000 -> error(no_planner_package) end,
        Events = loom_code_store:list_events(AT#task.project_id),
        ?assertEqual(1, length([E || E <- Events, E#event.type =:= repair_plan_applied]))
    end).

supervised_followups_require_separate_approvals_test() ->
    with_project(#{merge_enabled => true}, #{result => plan([followup()])}, fun(C, Sup, A, B) ->
        AP = pid(C, A), fail(AP, validation),
        wait(fun() -> (task(C, A))#task.status =:= ready end),
        AT = task(C, A), [Added] = maps:get(added_tasks, lists:last(AT#task.repair_history)),
        complete(AP),
        Merge = child(Sup, loom_merge_coordinator),
        await_approval(Merge, A),
        ?assertEqual(waiting_dependencies, (task(C, Added))#task.status),
        ok = loom_merge_coordinator:approve(Merge, A, <<"operator">>),
        wait(fun() -> (task(C, Added))#task.status =:= ready end),
        complete(pid(C, Added)), await_approval(Merge, Added),
        ?assertEqual(active, (maps:get(project, loom_code_project_coordinator:get_status(C)))#project.status),
        ?assertEqual(waiting_dependencies, (task(C, B))#task.status),
        ok = loom_merge_coordinator:approve(Merge, Added, <<"operator">>),
        wait(fun() -> (task(C, B))#task.status =:= ready end),
        complete(pid(C, B)), await_approval(Merge, B),
        ok = loom_merge_coordinator:approve(Merge, B, <<"operator">>),
        wait(fun() -> (maps:get(project, loom_code_project_coordinator:get_status(C)))#project.status =:= completed end),
        ?assertEqual(2, length((task(C, A))#task.validation_history))
    end).

all_failure_phases_supply_feedback_test_() ->
    [?_test(with_project(#{}, #{result => plan([])}, fun(C, _, A, _) ->
        AP = pid(C, A), fail(AP, Phase),
        wait(fun() -> (task(C, A))#task.status =:= ready end),
        receive {planner_package, Package} ->
            ?assertMatch([_ | _], maps:get(Field, Package))
        after 1000 -> error(no_planner_package) end,
        ?assertEqual(1, maps:get(attempts, (task(C, A))#task.retry_policy))
    end)) || {Phase, Field} <- [{execution, execution_history}, {validation, validation_history},
                               {review, review_history}, {reject, review_history}]].

malformed_plan_escalates_without_graph_mutation_test() ->
    Bad = (followup())#{<<"dependencies">> => [<<"follow">>]},
    with_project(#{}, #{result => plan([Bad])}, fun(C, _, A, B) ->
        fail(pid(C, A), execution), await_escalation(C, A),
        ?assertEqual([A], (task(C, B))#task.dependencies),
        ?assertEqual(2, map_size(maps:get(task_pids, loom_code_project_coordinator:get_status(C)))),
        ?assertEqual(invalid_repair_plan, maps:get(reason, lists:last((task(C, A))#task.repair_history)))
    end).

project_round_limit_cannot_be_reset_by_followups_test() ->
    with_project(#{repair_limits => #{max_replans => 1}}, #{result => plan([followup()])}, fun(C, _, A, _) ->
        fail(pid(C, A), execution), wait(fun() -> (task(C, A))#task.status =:= ready end),
        [Added] = maps:get(added_tasks, lists:last((task(C, A))#task.repair_history)),
        complete(pid(C, A)), wait(fun() -> (task(C, Added))#task.status =:= ready end),
        fail(pid(C, Added), execution), await_escalation(C, Added),
        ?assertEqual(repair_round_limit, maps:get(reason, lists:last((task(C, Added))#task.repair_history)))
    end).

task_attempt_limit_test() ->
    with_project(#{}, #{result => plan([])}, fun(C, _, A, _) ->
        lists:foreach(fun(_) ->
            fail(pid(C, A), execution), wait(fun() -> (task(C, A))#task.status =:= ready end)
        end, [1, 2]),
        fail(pid(C, A), execution), await_escalation(C, A),
        ?assertEqual(retry_policy_exhausted, maps:get(reason, lists:last((task(C, A))#task.repair_history))),
        ?assertEqual(3, length((task(C, A))#task.execution_history))
    end).

added_task_limit_rejects_whole_revision_test() ->
    with_project(#{repair_limits => #{max_added_tasks => 1}}, #{result => plan([followup()])}, fun(C, _, A, B) ->
        fail(pid(C, A), execution), wait(fun() -> (task(C, A))#task.status =:= ready end),
        Before = (task(C, B))#task.dependencies,
        fail(pid(C, A), execution), await_escalation(C, A),
        ?assertEqual(repair_task_limit, maps:get(reason, lists:last((task(C, A))#task.repair_history))),
        ?assertEqual(Before, (task(C, B))#task.dependencies),
        ?assertEqual(3, map_size(maps:get(task_pids, loom_code_project_coordinator:get_status(C))))
    end).

cancelled_task_ignores_late_plan_test() ->
    with_project(#{}, #{result => plan([followup()]), block => true}, fun(C, Sup, A, B) ->
        fail(pid(C, A), execution),
        {Job, Package} = receive {planner_blocked, J, P} -> {J, P} after 1000 -> error(no_job) end,
        ?assert(maps:is_key(task, Package)),
        ok = loom_code_scheduler:cancel(child(Sup, loom_code_scheduler), A, <<"operator">>, <<"stop">>),
        %% Inject the already-computed response to exercise the delivery race.
        Repair = child(Sup, loom_repair_coordinator), Repair ! {repair_result, Job, plan([followup()])},
        _ = sys:get_state(Repair),
        ?assertEqual(cancelled, (task(C, A))#task.status),
        ?assertEqual([A], (task(C, B))#task.dependencies),
        wait(fun() -> map_size(maps:get(active, loom_code_capacity_manager:status())) =:= 0 end)
    end).

timeout_stops_planner_and_releases_capacity_test() ->
    with_project(#{repair_limits => #{timeout_ms => 100}}, #{block => true}, fun(C, _, A, _) ->
        fail(pid(C, A), execution),
        Job = receive {planner_blocked, J, _} -> J after 1000 -> error(no_job) end,
        Ref = monitor(process, Job), await_escalation(C, A),
        receive {'DOWN', Ref, process, Job, _} -> ok after 1000 -> error(job_leaked) end,
        ?assertEqual(repair_timeout, maps:get(reason, lists:last((task(C, A))#task.repair_history))),
        ?assertEqual(0, map_size(maps:get(active, loom_code_capacity_manager:status())))
    end).

budget_denial_prevents_planning_test() ->
    with_project(#{capacity_options => #{global_budget => 0}}, #{result => plan([])}, fun(C, _, A, _) ->
        fail(pid(C, A), execution), await_escalation(C, A),
        ?assertEqual(budget_exhausted, maps:get(reason, lists:last((task(C, A))#task.repair_history))),
        receive {planner_package, _} -> error(planner_launched) after 0 -> ok end
    end).

queued_repair_cancel_returns_capacity_test() ->
    with_project(#{}, #{result => plan([])}, fun(C, Sup, A, _) ->
        {granted, Ref} = loom_code_capacity_manager:request(<<"other">>, <<"busy">>, <<"operator">>, normal, self()),
        fail(pid(C, A), execution), wait(fun() -> maps:get(queued, loom_code_capacity_manager:status()) =:= 1 end),
        ok = loom_code_scheduler:cancel(child(Sup, loom_code_scheduler), A, <<"operator">>, <<"stop">>),
        wait(fun() -> maps:get(queued, loom_code_capacity_manager:status()) =:= 0 end),
        ok = loom_code_capacity_manager:release(Ref),
        ?assertEqual(0, map_size(maps:get(active, loom_code_capacity_manager:status())))
    end).

queued_repair_rechecks_budget_before_launch_test() ->
    with_project(#{capacity_options => #{global_budget => 1}}, #{result => plan([])}, fun(C, _, A, _) ->
        {granted, Ref} = loom_code_capacity_manager:request(<<"other">>, <<"busy">>, <<"operator">>, normal, self()),
        fail(pid(C, A), execution), wait(fun() -> maps:get(queued, loom_code_capacity_manager:status()) =:= 1 end),
        ok = loom_code_capacity_manager:report_cost(<<"other">>, 1),
        ok = loom_code_capacity_manager:release(Ref), await_escalation(C, A),
        ?assertEqual(budget_exhausted, maps:get(reason, lists:last((task(C, A))#task.repair_history))),
        ?assertEqual(0, map_size(maps:get(active, loom_code_capacity_manager:status()))),
        receive {planner_package, _} -> error(planner_launched) after 0 -> ok end
    end).

started_consumers_cannot_be_rewritten_test() ->
    ok = loom_code_store:init(),
    Source = #task{id = <<"a">>, project_id = <<"p">>},
    Consumer = #task{id = <<"b">>, dependencies = [<<"a">>], status = running},
    {repair, Plan} = loom_repair:normalize(plan([followup()])),
    ?assertEqual({error, dependent_already_started}, loom_repair:revise(Source, [Source, Consumer], Plan, 10)).

changed_repository_invalidates_plan_test() ->
    with_project(#{}, #{result => plan([]), advance_repository => true}, fun(C, _, A, _) ->
        fail(pid(C, A), execution), await_escalation(C, A),
        ?assertEqual(repository_changed_during_planning,
                     maps:get(reason, lists:last((task(C, A))#task.repair_history)))
    end).

repair_reads_failed_worktree_head_test() ->
    with_project(#{}, #{result => plan([])}, fun(C, _, A, _) ->
        AT = task(C, A), Repo = AT#task.worktree,
        {ok, Before} = loom_repo_manager:current_commit(Repo),
        loom_repository_context_tests:git(Repo, ["commit", "--allow-empty", "-m", "Failed execution checkpoint"]),
        {ok, After} = loom_repo_manager:current_commit(Repo),
        ?assertNotEqual(Before, After),
        fail(pid(C, A), execution), wait(fun() -> (task(C, A))#task.status =:= ready end),
        receive {planner_package, Package} ->
            ?assertEqual(unicode:characters_to_binary(After),
                maps:get(baseline_revision, maps:get(repository_context, Package)))
        after 1000 -> error(no_planner_package) end
    end).

protocol_rejects_scope_and_bad_graphs_test() ->
    ?assertMatch({operator, _}, loom_repair:normalize({ok, #{<<"decision">> => <<"approve">>}})),
    {ok, P} = plan([]),
    ?assertMatch({operator, _}, loom_repair:normalize({ok, P#{<<"autonomy_level">> => <<"trusted">>}})),
    ?assertMatch({operator, _}, loom_repair:normalize(plan([(followup())#{<<"dependencies">> => [<<"existing-task">>]}]))),
    ?assertMatch({operator, _}, loom_repair:normalize(plan([followup(), followup()]))),
    ?assertMatch({operator, _}, loom_repair:normalize({ok, P#{<<"instructions">> => <<" ">>}})),
    ?assertMatch({operator, _}, loom_repair:normalize(plan(lists:duplicate(11, followup())))),
    ?assertEqual(false, loom_repair:valid_config(#{timeout_ms => 0})).

replan(Package, Options) ->
    Observer = maps:get(observer, Options),
    case maps:get(block, Options, false) of
        true -> Observer ! {planner_blocked, self(), Package}, receive continue -> ok end;
        false -> Observer ! {planner_package, Package}
    end,
    case maps:get(advance_repository, Options, false) of
        true -> loom_repository_context_tests:git(maps:get(repo_path, maps:get(repository_snapshot, Options)),
                    ["commit", "--allow-empty", "-m", "Concurrent repository change"]);
        false -> ok
    end,
    {ok, Response} = maps:get(result, Options, plan([])),
    {ok, Response#{runtime => #{cost => 0.25}}}.

run(#{task_id := Id, repair_instructions := Instructions}, _Options) ->
    case {binary:match(Id, <<"/a">>), Instructions} of
        {{_, _}, <<>>} -> {error, #{reason => <<"Parser rejected valid input">>}};
        _ -> {ok, #{summary => <<"Contract passes">>}}
    end.
review(_, _) -> {ok, #{verdict => accept, feedback => <<"Contract preserved">>, findings => []}}.
merge(_, _) -> {ok, #{commit_sha => <<"fake-integrated">>}}.

plan(Tasks) -> {ok, #{<<"decision">> => <<"repair">>, <<"reason">> => <<"Parser diagnosis">>,
    <<"instructions">> => <<"Repair the parser without changing its contract">>, <<"tasks">> => Tasks}}.
followup() -> #{<<"id">> => <<"follow">>, <<"title">> => <<"Regression coverage">>,
    <<"description">> => <<"Cover the diagnosed parser edge case">>,
    <<"acceptance_criteria">> => [<<"Regression stays fixed">>], <<"dependencies">> => []}.

fail(Pid, Phase) ->
    ok = loom_code_task:start_running(Pid),
    case Phase of
        execution -> loom_code_task:fail_running(Pid, #{reason => <<"bad parser">>});
        _ ->
            ok = loom_code_task:complete_running(Pid, #{summary => <<"implemented">>}),
            case Phase of
                validation -> loom_code_task:validation_result(Pid, failed, #{output => <<"Assertion failed">>});
                _ ->
                    ok = loom_code_task:validation_result(Pid, succeeded),
                    Verdict = case Phase of reject -> reject; review -> revision_required end,
                    loom_code_task:review_result(Pid, Verdict, #{feedback => <<"Handle empty input">>})
            end
    end.
complete(Pid) ->
    ok = loom_code_task:start_running(Pid), ok = loom_code_task:complete_running(Pid, #{}),
    ok = loom_code_task:validation_result(Pid, succeeded), ok = loom_code_task:review_result(Pid, accept).

with_project(Extra, AdapterOptions, Fun) ->
    %% Pin explicitly: without it, this inherits whatever backend an
    %% earlier-run test module last set (application:set_env is
    %% process-global), and a stray leftover backend=mnesia would let
    %% cost-ledger entries leak across unrelated test modules, since the
    %% durable backend's init/0 is deliberately non-destructive.
    application:set_env(loom_code_store, backend, loom_code_store_ets),
    ok = loom_code_store:init(),
    {ok, Capacity} = loom_code_capacity_manager:start_link(maps:merge(#{max_workers => 1}, maps:get(capacity_options, Extra, #{}))),
    try loom_repository_context_tests:with_repo(fun(Repo) ->
        Id = loom_code_store:next_id("repair-project"), A = <<Id/binary, "/a">>, B = <<Id/binary, "/b">>,
        Project = #project{id = Id, autonomy_level = maps:get(autonomy, Extra, supervised),
            objective_document = #objective_document{objective = <<"Fix parser contract">>}},
        Base = #task{project_id = Id, title = <<"Parser">>, description = <<"Implement parser">>,
            acceptance_criteria = [<<"Existing contract passes">>], autonomy_level = Project#project.autonomy_level},
        Config = maps:merge(#{adapter => ?MODULE, adapter_options => AdapterOptions#{observer => self()}},
                            maps:get(repair_limits, Extra, #{})),
        %% No real worktrees needed by fake workers; repo_path is still available
        %% to the planner through prepared task.worktree for repository evidence.
        Options = maps:merge(#{repair_planner => Config, worker_adapter => ?MODULE,
            review_adapter => ?MODULE, merge_backend => ?MODULE}, Extra),
        Tasks = [Base#task{id = A, worktree = Repo}, Base#task{id = B, dependencies = [A]}],
        {ok, Sup} = loom_code_project_sup:start_link(Project, Tasks, Options), unlink(Sup),
        try
            C = child(Sup, loom_code_project_coordinator),
            wait(fun() -> maps:is_key(A, maps:get(task_pids, loom_code_project_coordinator:get_status(C))) end),
            case maps:get(scheduler_enabled, Extra, false) of
                false -> wait(fun() -> (task(C, A))#task.status =:= ready end);
                true -> ok
            end,
            Fun(C, Sup, A, B)
        after
            Ref = monitor(process, Sup), exit(Sup, shutdown),
            receive {'DOWN', Ref, process, Sup, _} -> ok after 2000 -> error(shutdown_timeout) end
        end
    end) after gen_server:stop(Capacity), flush_planner() end.

flush_planner() -> receive {planner_package, _} -> flush_planner() after 0 -> ok end.
child(Sup, Id) -> {Id, Pid, _, _} = lists:keyfind(Id, 1, supervisor:which_children(Sup)), Pid.
pid(C, Id) -> loom_code_project_coordinator:get_task_pid(C, Id).
task(C, Id) -> loom_code_task:get_task(pid(C, Id)).
await_escalation(C, Id) -> wait(fun() -> (task(C, Id))#task.status =:= escalated_for_human_review end).
await_approval(Merge, Id) -> wait(fun() -> maps:is_key(Id, maps:get(pending_approval, loom_merge_coordinator:status(Merge))) end).
wait(Fun) -> wait(Fun, 300).
wait(_, 0) -> error(wait_timeout);
wait(Fun, N) -> case Fun() of true -> ok; false -> timer:sleep(5), wait(Fun, N - 1) end.
