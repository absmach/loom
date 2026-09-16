-module(loom_acceptance_tests).
-include_lib("eunit/include/eunit.hrl").
-include("loom_code_store.hrl").
-export([assess/2, merge/2]).

%% Deterministic assessors and merges exercise the project lifecycle without models.
integrated_graph_waits_for_independent_acceptance_test() ->
    with_project(#{}, #{block => true}, fun(C, Sup, A, B, _) ->
        complete_originals(C, A, B),
        {Job, Package} = blocked(),
        ?assertEqual(evaluating, (project(C))#project.status),
        ?assertEqual(completed, (task(C, A))#task.status),
        ?assertEqual(completed, (task(C, B))#task.status),
        ?assertEqual(2, map_size(maps:get(merged, loom_merge_coordinator:status(child(Sup, loom_merge_coordinator))))),
        ?assertEqual(0, event_count(C, project_completed)),
        ?assertEqual([<<"The parser handles empty input">>],
                     maps:get(acceptance_criteria, maps:get(objective, Package))),
        ?assert(maps:is_key(baseline_revision, maps:get(repository_context, Package))),
        Job ! {acceptance_continue, followup},
        wait(fun() -> maps:get(status, acceptance(C)) =:= followup end),
        ?assertEqual(active, (project(C))#project.status),
        ?assertEqual(0, event_count(C, project_completed)),
        ?assertEqual(4, map_size(maps:get(task_pids, loom_code_project_coordinator:get_status(C))))
    end).

followups_preserve_contracts_and_require_separate_approvals_test() ->
    with_project(#{autonomy => supervised}, #{result => followup_once}, fun(C, Sup, A, B, _) ->
        Original = (project(C))#project.objective_document,
        BeforeA = task(C, A), BeforeB = task(C, B),
        Merge = child(Sup, loom_merge_coordinator),
        complete(C, A), approve(Merge, A), complete(C, B),
        ?assertEqual(active, (project(C))#project.status),
        assert_no_assessment(), approve(Merge, B),
        wait(fun() -> maps:get(status, acceptance(C)) =:= followup end),
        [FirstId, SecondId] = added_ids(C),
        First = task(C, FirstId), Second = task(C, SecondId),
        ?assertEqual(lists:sort([A, B]), lists:sort(First#task.dependencies)),
        ?assertEqual([FirstId], Second#task.dependencies),
        ?assertEqual([A], (task(C, B))#task.dependencies),
        ?assertEqual(BeforeA#task.acceptance_criteria, (task(C, A))#task.acceptance_criteria),
        ?assertEqual(BeforeB#task.acceptance_criteria, (task(C, B))#task.acceptance_criteria),
        ?assertEqual(Original, (project(C))#project.objective_document),
        lists:foreach(fun(T) ->
            ?assertEqual(supervised, T#task.autonomy_level),
            ?assertEqual(<<"original-operator">>, T#task.requested_by),
            ?assertEqual(codex, T#task.worker_type),
            ?assertEqual(600, T#task.timeout),
            ?assertEqual(3, maps:get(max_attempts, T#task.retry_policy)),
            ?assertEqual(0, maps:get(attempts, T#task.retry_policy))
        end, [First, Second]),
        complete(C, FirstId), await_approval(Merge, FirstId),
        ?assertEqual(waiting_dependencies, (task(C, SecondId))#task.status),
        ?assertEqual(2, map_size(maps:get(merged, loom_merge_coordinator:status(Merge)))),
        ok = loom_merge_coordinator:approve(Merge, FirstId, <<"operator">>),
        complete(C, SecondId), await_approval(Merge, SecondId),
        ?assertEqual(active, (project(C))#project.status),
        ok = loom_merge_coordinator:approve(Merge, SecondId, <<"operator">>),
        await_status(C, completed),
        ?assertEqual(accepted, maps:get(status, acceptance(C))),
        ?assertEqual(2, maps:get(round, acceptance(C))),
        ?assertEqual(4, map_size(maps:get(merged, loom_merge_coordinator:status(Merge)))),
        ?assertEqual(1, event_count(C, project_completed)),
        ?assertEqual(1, event_count(C, objective_followups_created)),
        ?assertEqual(1, event_count(C, objective_accepted))
    end).

accepted_result_completes_once_and_reports_cost_test() ->
    with_project(#{}, #{result => accepted}, fun(C, _, A, B, _) ->
        complete_originals(C, A, B), await_status(C, completed),
        ?assertEqual(accepted, maps:get(status, acceptance(C))),
        ?assertEqual(1, maps:get(round, acceptance(C))),
        ?assertEqual(1, length(maps:get(history, acceptance(C)))),
        ?assertEqual(ok, loom_code_project_coordinator:complete_project(C)),
        ?assertEqual(1, event_count(C, project_completed)),
        #{active := Active, queued := Queued, costs := Costs} = loom_code_capacity_manager:status(),
        ?assertEqual(0, map_size(Active)), ?assertEqual(0, Queued),
        ?assertEqual(0.25, maps:get((project(C))#project.id, Costs))
    end).

invalid_or_unknown_evidence_escalates_test_() ->
    [?_test(with_project(#{}, #{result => Kind}, fun(C, _, A, B, _) ->
        complete_originals(C, A, B), await_status(C, escalated_for_human_review),
        ?assertEqual(Reason, maps:get(reason, acceptance(C))),
        ?assertEqual(2, map_size(maps:get(task_pids, loom_code_project_coordinator:get_status(C)))),
        ?assertEqual(0, event_count(C, project_completed))
    end)) || {Kind, Reason} <- [{missing_evidence, invalid_acceptance_result},
                                {invented_evidence, invalid_acceptance_result},
                                {operator, <<"Operator evidence is required">>}]].

round_limit_cannot_be_reset_by_followups_test() ->
    with_project(#{acceptance_limits => #{max_rounds => 2}}, #{result => followup}, fun(C, _, A, B, _) ->
        complete_originals(C, A, B), wait(fun() -> maps:get(status, acceptance(C)) =:= followup end),
        [First, Second] = added_ids(C), complete(C, First), complete(C, Second),
        await_status(C, escalated_for_human_review),
        ?assertEqual(acceptance_round_limit, maps:get(reason, acceptance(C))),
        ?assertEqual(2, maps:get(round, acceptance(C))),
        ?assertEqual(4, map_size(maps:get(task_pids, loom_code_project_coordinator:get_status(C)))),
        ?assertEqual({error, acceptance_round_limit},
                     loom_code_project_coordinator:resolve_acceptance(C, 2, retry, <<"operator">>))
    end).

task_limit_rejects_whole_followup_graph_test() ->
    with_project(#{acceptance_limits => #{max_added_tasks => 3}}, #{result => followup}, fun(C, _, A, B, _) ->
        complete_originals(C, A, B), wait(fun() -> maps:get(status, acceptance(C)) =:= followup end),
        [First, Second] = added_ids(C), complete(C, First), complete(C, Second),
        await_status(C, escalated_for_human_review),
        ?assertEqual(acceptance_task_limit, maps:get(reason, acceptance(C))),
        ?assertEqual(4, map_size(maps:get(task_pids, loom_code_project_coordinator:get_status(C)))),
        ?assertEqual([A], (task(C, B))#task.dependencies),
        ?assertEqual([First], (task(C, Second))#task.dependencies)
    end).

retry_uses_new_round_and_rejects_stale_delivery_test() ->
    with_project(#{}, #{block => true}, fun(C, _, A, B, _) ->
        complete_originals(C, A, B), {FirstJob, _} = blocked(),
        FirstJob ! {acceptance_continue, operator}, await_status(C, escalated_for_human_review),
        ?assertEqual({error, stale_acceptance_round},
                     loom_code_project_coordinator:resolve_acceptance(C, 0, retry, <<"operator">>)),
        ok = loom_code_project_coordinator:resolve_acceptance(C, 1, retry, <<"operator">>),
        {NextJob, _} = blocked(),
        ?assertEqual(2, maps:get(round, acceptance(C))),
        ?assertEqual({error, stale_acceptance_round},
                     loom_code_project_coordinator:acceptance_result(C, 1, {error, obsolete_failure})),
        ?assertEqual(evaluating, (project(C))#project.status),
        NextJob ! {acceptance_continue, accepted}, await_status(C, completed),
        ?assertEqual(2, length(maps:get(history, acceptance(C))))
    end).

abandon_stops_assessor_and_ignores_late_delivery_test() ->
    with_project(#{}, #{block => true}, fun(C, Sup, A, B, _) ->
        complete_originals(C, A, B), {Job, Package} = blocked(), Ref = monitor(process, Job),
        ok = loom_code_project_coordinator:resolve_acceptance(C, 1, abandon, <<"operator">>),
        receive {'DOWN', Ref, process, Job, _} -> ok after 1000 -> error(assessor_leaked) end,
        Acceptance = child(Sup, loom_acceptance_coordinator),
        Acceptance ! {acceptance_result, Job, response(followup, Package)},
        _ = sys:get_state(Acceptance),
        ?assertEqual(failed, (project(C))#project.status),
        ?assertEqual(abandoned, maps:get(status, acceptance(C))),
        ?assertEqual(2, map_size(maps:get(task_pids, loom_code_project_coordinator:get_status(C)))),
        ?assertEqual({error, stale_acceptance_round},
                     loom_code_project_coordinator:acceptance_result(C, 1, {error, obsolete_failure})),
        await_capacity_empty()
    end).

deadline_stops_assessor_and_releases_capacity_test() ->
    with_project(#{acceptance_limits => #{timeout_ms => 100}}, #{block => true}, fun(C, _, A, B, _) ->
        complete_originals(C, A, B), {Job, _} = blocked(), Ref = monitor(process, Job),
        await_status(C, escalated_for_human_review),
        receive {'DOWN', Ref, process, Job, _} -> ok after 1000 -> error(assessor_leaked) end,
        ?assertEqual(acceptance_timeout, maps:get(reason, acceptance(C))), await_capacity_empty()
    end).

budget_denial_prevents_assessment_test() ->
    with_project(#{capacity_options => #{global_budget => 0}}, #{}, fun(C, _, A, B, _) ->
        complete_originals(C, A, B), await_status(C, escalated_for_human_review),
        ?assertEqual(budget_exhausted, maps:get(reason, acceptance(C))),
        assert_no_assessment(), await_capacity_empty()
    end).

queued_assessment_rechecks_budget_before_launch_test() ->
    with_project(#{capacity_options => #{global_budget => 1}}, #{}, fun(C, _, A, B, _) ->
        {granted, Ref} = occupy_capacity(),
        complete_originals(C, A, B), await_queued(),
        ok = loom_code_capacity_manager:report_cost(<<"other-project">>, 1),
        ok = loom_code_capacity_manager:release(Ref), await_status(C, escalated_for_human_review),
        ?assertEqual(budget_exhausted, maps:get(reason, acceptance(C))),
        assert_no_assessment(), await_capacity_empty()
    end).

queued_assessment_abandon_releases_request_test() ->
    with_project(#{}, #{}, fun(C, _, A, B, _) ->
        {granted, Ref} = occupy_capacity(),
        complete_originals(C, A, B), await_queued(),
        ok = loom_code_project_coordinator:resolve_acceptance(C, 1, abandon, <<"operator">>),
        wait(fun() -> maps:get(queued, loom_code_capacity_manager:status()) =:= 0 end),
        ok = loom_code_capacity_manager:release(Ref),
        ?assertEqual(failed, (project(C))#project.status),
        assert_no_assessment(), await_capacity_empty()
    end).

queue_wait_counts_toward_deadline_test() ->
    with_project(#{acceptance_limits => #{timeout_ms => 100}}, #{}, fun(C, _, A, B, _) ->
        {granted, Ref} = occupy_capacity(),
        complete_originals(C, A, B), await_status(C, escalated_for_human_review),
        ?assertEqual(acceptance_timeout, maps:get(reason, acceptance(C))),
        ?assertEqual(0, maps:get(queued, loom_code_capacity_manager:status())),
        ok = loom_code_capacity_manager:release(Ref), assert_no_assessment(), await_capacity_empty()
    end).

changed_repository_invalidates_assessment_test() ->
    with_project(#{}, #{block => true}, fun(C, _, A, B, Repo) ->
        complete_originals(C, A, B), {Job, _} = blocked(),
        loom_repository_context_tests:git(Repo, ["commit", "--allow-empty", "-m", "Concurrent change"]),
        Job ! {acceptance_continue, accepted}, await_status(C, escalated_for_human_review),
        ?assertEqual(repository_changed_during_planning, maps:get(reason, acceptance(C))),
        ?assertEqual(0, event_count(C, project_completed))
    end).

assessment_reads_current_target_revision_test() ->
    with_project(#{}, #{block => true}, fun(C, _, A, B, Repo) ->
        {ok, Before} = loom_repo_manager:current_commit(Repo),
        loom_repository_context_tests:git(Repo, ["commit", "--allow-empty", "-m", "Integrated change"]),
        {ok, After} = loom_repo_manager:current_commit(Repo), ?assertNotEqual(Before, After),
        complete_originals(C, A, B), {Job, Package} = blocked(),
        ?assertEqual(unicode:characters_to_binary(After),
                     maps:get(baseline_revision, maps:get(repository_context, Package))),
        Job ! {acceptance_continue, accepted}, await_status(C, completed)
    end).

repository_evidence_requires_successful_read_at_current_revision_test_() ->
    [?_test(with_project(#{}, #{result => Kind}, fun(C, _, A, B, _) ->
        complete_originals(C, A, B), await_status(C, Status),
        ?assertEqual(AcceptanceStatus, maps:get(status, acceptance(C))),
        case Status of
            completed -> ?assertEqual(1, event_count(C, project_completed));
            _ -> ?assertEqual(invalid_acceptance_result, maps:get(reason, acceptance(C)))
        end
    end)) || {Kind, Status, AcceptanceStatus} <-
        [{read_repository, completed, accepted},
         {list_repository, escalated_for_human_review, escalated},
         {wrong_repository_revision, escalated_for_human_review, escalated}]].

missing_original_criteria_cannot_be_accepted_test() ->
    with_project(#{objective_criteria => []}, #{result => accepted}, fun(C, _, A, B, _) ->
        complete_originals(C, A, B), await_status(C, escalated_for_human_review),
        ?assertEqual(invalid_acceptance_result, maps:get(reason, acceptance(C))),
        ?assertEqual(0, event_count(C, project_completed))
    end).

project_restart_resumes_in_flight_acceptance_round_test() ->
    with_project(#{}, #{block => true}, fun(C, Sup, A, B, _) ->
        complete_originals(C, A, B), {FirstJob, _} = blocked(),
        FirstJob ! {acceptance_continue, operator}, await_status(C, escalated_for_human_review),
        ok = loom_code_project_coordinator:resolve_acceptance(C, 1, retry, <<"operator">>),
        {SecondJob, _} = blocked(), JobRef = monitor(process, SecondJob),
        Before = project(C), StoredTasks = stored_tasks(Before#project.id),
        %% The restart kills the in-flight round-2 assessor job along with its
        %% coordinator -- exactly like every other restart -- but nothing was
        %% mutated by it (the assessor is read-only until its result is applied),
        %% so the project itself resumes rather than halting.
        NextC = restart_project(Sup, C),
        receive {'DOWN', JobRef, process, SecondJob, _} -> ok after 1000 -> error(assessor_leaked) end,
        await_status(NextC, evaluating),
        After = project(NextC), State = After#project.acceptance,
        ?assertEqual(evaluating, maps:get(status, State)),
        ?assertEqual(2, maps:get(round, State)),
        ?assertEqual(maps:get(history, Before#project.acceptance), maps:get(history, State)),
        ?assertEqual(Before#project.objective_document, After#project.objective_document),
        ?assertEqual(StoredTasks, stored_tasks(Before#project.id)),
        ?assertEqual(completed, (task(NextC, A))#task.status),
        ?assertEqual(completed, (task(NextC, B))#task.status),
        %% The restarted coordinator's own unmodified bootstrap redispatches a
        %% fresh round-2 assessor -- no acceptance-specific restart code needed.
        {ThirdJob, _} = blocked(),
        ThirdJob ! {acceptance_continue, accepted}, await_status(NextC, completed),
        ?assertEqual(1, event_count(NextC, project_completed))
    end).

restart_reconstructs_acceptance_added_budget_test() ->
    with_project(#{acceptance_limits => #{max_added_tasks => 2}}, #{block => true}, fun(C, Sup, A, B, _) ->
        complete_originals(C, A, B), {FirstJob, _} = blocked(),
        FirstJob ! {acceptance_continue, followup},
        wait(fun() -> maps:get(status, acceptance(C)) =:= followup end),
        [FirstId, SecondId] = added_ids(C),
        %% Round 1's followup already spends the whole max_added_tasks budget
        %% (2). A restart must reconstruct that spend from the stored
        %% acceptance history in loom_code_project_coordinator:init/1, not
        %% silently reset it to 0 -- otherwise round 2 below would be free
        %% to add another 2 tasks despite the budget being exhausted.
        NextC = restart_project(Sup, C),
        ?assertEqual(active, (project(NextC))#project.status),
        complete(NextC, FirstId), complete(NextC, SecondId),
        {SecondJob, _} = blocked(),
        SecondJob ! {acceptance_continue, followup},
        await_status(NextC, escalated_for_human_review),
        ?assertEqual(acceptance_task_limit, maps:get(reason, acceptance(NextC))),
        ?assertEqual(2, maps:get(round, acceptance(NextC))),
        assert_no_assessment(), await_capacity_empty()
    end).

project_restart_preserves_terminal_acceptance_test_() ->
    [?_test(with_project(#{}, #{block => true}, fun(C, Sup, A, B, _) ->
        complete_originals(C, A, B), {Job, _} = blocked(),
        case Kind of
            accepted -> Job ! {acceptance_continue, accepted}, await_status(C, completed);
            abandoned -> ok = loom_code_project_coordinator:resolve_acceptance(C, 1, abandon, <<"operator">>)
        end,
        Before = project(C), StoredTasks = stored_tasks(Before#project.id),
        CompletedEvents = event_count(C, project_completed),
        NextC = restart_project(Sup, C),
        ?assertEqual(Before, project(NextC)),
        ?assertEqual(StoredTasks, stored_tasks(Before#project.id)),
        ?assertEqual(#{}, maps:get(task_pids, loom_code_project_coordinator:get_status(NextC))),
        ?assertEqual(CompletedEvents, event_count(NextC, project_completed)),
        assert_no_assessment(), await_capacity_empty()
    end)) || Kind <- [accepted, abandoned]].

protocol_rejects_incomplete_criteria_and_contract_changes_test() ->
    Known = [<<"evidence-1">>], Met = criterion(<<"met">>, Known),
    Base = #{<<"decision">> => <<"accepted">>, <<"reason">> => <<"Verified">>,
             <<"criteria">> => [Met], <<"tasks">> => []},
    Bad = [Base#{<<"criteria">> => []}, Base#{<<"criteria">> => [Met, Met]},
           Base#{<<"criteria">> => [Met#{<<"index">> => 2}]},
           Base#{<<"criteria">> => [criterion(<<"unmet">>, [])]},
           Base#{<<"criteria">> => [criterion(<<"unknown">>, [])]},
           Base#{<<"criteria">> => [criterion(<<"met">>, [])]},
           Base#{<<"criteria">> => [criterion(<<"met">>, [<<"invented">>])]},
           Base#{<<"autonomy_level">> => <<"trusted">>},
           Base#{<<"reason">> => <<" ">>}],
    lists:foreach(fun(R) -> ?assertEqual({error, invalid_acceptance_result},
                                       loom_acceptance:normalize({ok, R}, 1, Known)) end, Bad),
    Followup = Base#{<<"decision">> => <<"followup">>, <<"criteria">> => [criterion(<<"unmet">>, [])]},
    [First, Second] = followups(),
    BadGraphs = [[], [First, First], [First#{<<"dependencies">> => [<<"original-task">>]}],
                 [First#{<<"dependencies">> => [<<"second">>]}, Second],
                 [First#{<<"acceptance_criteria">> => []}]],
    lists:foreach(fun(Tasks) -> ?assertEqual({error, invalid_acceptance_result},
        loom_acceptance:normalize({ok, Followup#{<<"tasks">> => Tasks}}, 1, Known)) end, BadGraphs),
    ?assertEqual(false, loom_acceptance:valid_config(#{max_rounds => 0})),
    ?assertEqual(false, loom_acceptance:valid_config(#{timeout_ms => 0})).

assess(Package, Options) ->
    Observer = maps:get(observer, Options),
    Kind = case maps:get(block, Options, false) of
        true -> Observer ! {assessor_blocked, self(), Package},
                receive {acceptance_continue, Result} -> Result end;
        false -> Observer ! {assessor_package, Package}, maps:get(result, Options, accepted)
    end,
    case Kind of
        K when K =:= read_repository; K =:= list_repository; K =:= wrong_repository_revision ->
            Snapshot = maps:get(repository_snapshot, Options),
            Tool = case K of list_repository -> <<"loom_list_files">>; _ -> <<"loom_read_file">> end,
            Args = case K of list_repository -> #{}; _ -> #{<<"path">> => <<"README.md">>} end,
            {ok, _} = loom_repository_context:call(Snapshot, Tool, Args),
            Revision = case K of wrong_repository_revision -> <<"obsolete">>;
                                _ -> maps:get(baseline_revision, Snapshot) end,
            {ok, R} = response(accepted, Package),
            {ok, R#{<<"criteria">> => [criterion(<<"met">>, [<<"repository:README.md">>])],
                    planning_context => #{baseline_revision => Revision,
                        tool_calls => [#{tool => Tool, status => ok, arguments => Args}]}}};
        _ -> response(Kind, Package)
    end.

response(followup_once, Package) ->
    response(case length(maps:get(tasks, Package)) of 2 -> followup; _ -> accepted end, Package);
response(Kind, Package) ->
    [Evidence | _] = maps:get(evidence, Package),
    {Decision, Status, Refs, Tasks, Reason} = case Kind of
        accepted -> {<<"accepted">>, <<"met">>, [maps:get(id, Evidence)], [], <<"Original criterion is met">>};
        followup -> {<<"followup">>, <<"unmet">>, [], followups(), <<"Empty input remains unsupported">>};
        operator -> {<<"operator">>, <<"unknown">>, [], [], <<"Operator evidence is required">>};
        missing_evidence -> {<<"accepted">>, <<"met">>, [], [], <<"No evidence supplied">>};
        invented_evidence -> {<<"accepted">>, <<"met">>, [<<"nonexistent-evidence">>], [], <<"Invented evidence">>}
    end,
    {ok, #{<<"decision">> => Decision, <<"reason">> => Reason,
           <<"criteria">> => [criterion(Status, Refs)], <<"tasks">> => Tasks,
           runtime => #{cost => 0.25}}}.

criterion(Status, Refs) -> #{<<"index">> => 1, <<"status">> => Status,
    <<"explanation">> => <<"Checked against the original parser contract">>, <<"evidence_ids">> => Refs}.
followups() ->
    [#{<<"id">> => <<"first">>, <<"title">> => <<"Handle empty input">>,
       <<"description">> => <<"Implement the missing original behavior">>,
       <<"acceptance_criteria">> => [<<"Empty input returns an empty result">>], <<"dependencies">> => []},
     #{<<"id">> => <<"second">>, <<"title">> => <<"Regression coverage">>,
       <<"description">> => <<"Exercise empty input against the integrated parser">>,
       <<"acceptance_criteria">> => [<<"The regression test passes">>], <<"dependencies">> => [<<"first">>]}].
merge(_, _) -> {ok, #{commit_sha => <<"fake-integrated">>}}.

with_project(Extra, AdapterOptions, Fun) ->
    %% Every other fixture in the suite pins this explicitly; without it,
    %% this module silently inherits whatever backend an earlier-run test
    %% module last set (application:set_env is process-global). That was
    %% invisible while nothing here read the store in aggregate, but the
    %% durable Mnesia backend's init/0 is deliberately non-destructive (the
    %% whole point of durability), so a stray leftover backend=mnesia would
    %% let cost-ledger entries leak across unrelated test modules.
    application:set_env(loom_code_store, backend, loom_code_store_ets),
    ok = loom_code_store:init(),
    {ok, Capacity} = loom_code_capacity_manager:start_link(maps:merge(#{max_workers => 1}, maps:get(capacity_options, Extra, #{}))),
    try loom_repository_context_tests:with_repo(fun(Repo) ->
        Id = loom_code_store:next_id("acceptance-project"), A = <<Id/binary, "/a">>, B = <<Id/binary, "/b">>,
        Objective = #objective_document{objective = <<"Implement the parser">>,
            acceptance_criteria = maps:get(objective_criteria, Extra, [<<"The parser handles empty input">>]),
            constraints = [<<"Keep the public parser API">>], non_goals = [<<"No new formats">>],
            clarifications = [#{question => <<"What does empty input mean?">>, answer => <<"An empty string">>}]},
        Project = #project{id = Id, requested_by = <<"original-operator">>,
            autonomy_level = maps:get(autonomy, Extra, trusted), objective_document = Objective},
        {ok, Baseline} = loom_repo_manager:current_commit(Repo),
        Base = #task{project_id = Id, title = <<"Parser implementation">>,
            description = <<"Implement the original parser contract">>,
            acceptance_criteria = [<<"Existing parser tests pass">>], worker_type = codex, timeout = 600,
            requested_by = Project#project.requested_by, autonomy_level = Project#project.autonomy_level,
            base_commit = unicode:characters_to_binary(Baseline)},
        Config = maps:merge(#{adapter => ?MODULE, adapter_options => AdapterOptions#{observer => self()}},
                            maps:get(acceptance_limits, Extra, #{})),
        Options = maps:merge(#{acceptance_planner => Config, merge_enabled => true, merge_backend => ?MODULE,
            repo_path => Repo, target_branch => "main", base_ref => Baseline}, Extra),
        {ok, Sup} = loom_code_project_sup:start_link(Project,
            [Base#task{id = A}, Base#task{id = B, dependencies = [A]}], Options), unlink(Sup),
        try
            C = child(Sup, loom_code_project_coordinator),
            wait(fun() -> maps:is_key(A, maps:get(task_pids, loom_code_project_coordinator:get_status(C))) end),
            wait(fun() -> (task(C, A))#task.status =:= ready end),
            Fun(C, Sup, A, B, Repo)
        after
            Ref = monitor(process, Sup), exit(Sup, shutdown),
            receive {'DOWN', Ref, process, Sup, _} -> ok after 2000 -> error(shutdown_timeout) end
        end
    end) after gen_server:stop(Capacity), flush_assessor() end.

complete_originals(C, A, B) -> complete(C, A), complete(C, B).
complete(C, Id) ->
    Pid = loom_code_project_coordinator:get_task_pid(C, Id),
    wait(fun() -> (loom_code_task:get_task(Pid))#task.status =:= ready end),
    ok = loom_code_task:start_running(Pid),
    ok = loom_code_task:complete_running(Pid, #{summary => <<"Parser code implemented">>}),
    ok = loom_code_task:validation_result(Pid, succeeded, #{output => <<"Existing tests pass">>}),
    ok = loom_code_task:review_result(Pid, accept, #{feedback => <<"Task contract is satisfied">>}).
approve(Merge, Id) -> await_approval(Merge, Id), loom_merge_coordinator:approve(Merge, Id, <<"operator">>).
await_approval(Merge, Id) -> wait(fun() -> maps:is_key(Id, maps:get(pending_approval, loom_merge_coordinator:status(Merge))) end).
blocked() -> receive {assessor_blocked, Job, Package} -> {Job, Package} after 1000 -> error(no_assessor) end.
assert_no_assessment() -> receive {assessor_package, _} -> error(unexpected_assessment);
                                 {assessor_blocked, _, _} -> error(unexpected_assessment) after 0 -> ok end.
flush_assessor() -> receive {assessor_package, _} -> flush_assessor();
                           {assessor_blocked, _, _} -> flush_assessor() after 0 -> ok end.
occupy_capacity() -> loom_code_capacity_manager:request(<<"other-project">>, <<"busy-task">>, <<"operator">>, normal, self()).
await_queued() -> wait(fun() -> maps:get(queued, loom_code_capacity_manager:status()) =:= 1 end).
await_capacity_empty() -> wait(fun() ->
    #{active := Active, queued := Queued} = loom_code_capacity_manager:status(), map_size(Active) =:= 0 andalso Queued =:= 0 end).
stored_tasks(Id) -> lists:keysort(#task.id, loom_code_store:list_by(tasks, fun(T) -> T#task.project_id =:= Id end)).
restart_project(Sup, OldC) ->
    Ref = monitor(process, OldC), exit(child(Sup, loom_acceptance_coordinator), kill),
    receive {'DOWN', Ref, process, OldC, _} -> ok after 2000 -> error(project_did_not_restart) end,
    wait(fun() -> case lists:keyfind(loom_code_project_coordinator, 1, supervisor:which_children(Sup)) of
        {_, Pid, _, _} when is_pid(Pid), Pid =/= OldC -> true;
        _ -> false
    end end),
    child(Sup, loom_code_project_coordinator).
child(Sup, Id) -> {Id, Pid, _, _} = lists:keyfind(Id, 1, supervisor:which_children(Sup)), Pid.
task(C, Id) -> loom_code_task:get_task(loom_code_project_coordinator:get_task_pid(C, Id)).
project(C) -> maps:get(project, loom_code_project_coordinator:get_status(C)).
acceptance(C) -> (project(C))#project.acceptance.
added_ids(C) -> maps:get(added_tasks, lists:last(maps:get(history, acceptance(C)))).
event_count(C, Type) -> length([E || E <- loom_code_store:list_events((project(C))#project.id), E#event.type =:= Type]).
await_status(C, Status) -> wait(fun() -> (project(C))#project.status =:= Status end).
wait(Fun) -> wait(Fun, 300).
wait(_, 0) -> error(wait_timeout);
wait(Fun, N) -> case Fun() of true -> ok; false -> timer:sleep(5), wait(Fun, N - 1) end.
