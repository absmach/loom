-module(loom_intake_tests).
-include_lib("eunit/include/eunit.hrl").
-include("loom_code_store.hrl").
-export([plan/2, start_project/3]).

answer_materializes_project_once_test() -> with_planner(#{}, fun(Planner) ->
    BeforeProjects = length(loom_code_store:list(projects)),
    BeforeTasks = length(loom_code_store:list(tasks)),
    {ok, #{intake_id := Id, status := awaiting_clarification, round := 1}} =
        loom_planner:plan_and_start(Planner, objective()),
    ?assertEqual(BeforeProjects, length(loom_code_store:list(projects))),
    ?assertEqual(BeforeTasks, length(loom_code_store:list(tasks))),
    {ok, Submitted = #{status := submitted, project_id := ProjectId, task_count := 1}} =
        loom_planner:answer_intake(Planner, Id, 1, <<"Keep existing behavior">>, <<"alice">>),
    ?assertEqual({ok, Submitted}, loom_planner:answer_intake(Planner, Id, 1, <<"Keep existing behavior">>, <<"alice">>)),
    ?assertEqual({error, intake_answer_conflict}, loom_planner:answer_intake(Planner, Id, 1, <<"Change behavior">>, <<"alice">>)),
    ?assertEqual(BeforeProjects + 1, length(loom_code_store:list(projects))),
    {ok, Project} = loom_code_store:get(projects, ProjectId),
    ?assertEqual(supervised, Project#project.autonomy_level),
    [Answer] = (Project#project.objective_document)#objective_document.clarifications,
    ?assertEqual(<<"alice">>, maps:get(answered_by, Answer)),
    ?assertEqual(Id, maps:get(intake_id, Project#project.planning_context)),
    ?assertEqual(2, calls())
end).

round_limits_and_stale_answers_test() -> with_planner(#{max_clarification_rounds => 2,
    adapter_options => #{mode => always_ask}}, fun(Planner) ->
    {ok, #{intake_id := Id}} = loom_planner:plan_and_start(Planner, objective()),
    ?assertEqual({error, stale_intake_round}, loom_planner:answer_intake(Planner, Id, 2, <<"answer">>, <<"alice">>)),
    {ok, #{status := awaiting_clarification, round := 2}} = loom_planner:answer_intake(Planner, Id, 1, <<"one">>, <<"alice">>),
    {ok, #{round := 2}} = loom_planner:answer_intake(Planner, Id, 1, <<"one">>, <<"alice">>),
    ?assertEqual(2, calls()),
    {ok, #{status := escalated, project_id := null}} = loom_planner:answer_intake(Planner, Id, 2, <<"two">>, <<"alice">>),
    ?assertEqual({error, intake_not_waiting}, loom_planner:answer_intake(Planner, Id, 3, <<"three">>, <<"alice">>)),
    ?assertEqual(1, calls())
end).

cancellation_and_invalid_answers_test() -> with_planner(#{}, fun(Planner) ->
    {ok, #{intake_id := Id}} = loom_planner:plan_and_start(Planner, objective()),
    lists:foreach(fun(Value) ->
        ?assertEqual({error, invalid_intake_answer}, loom_planner:answer_intake(Planner, Id, 1, Value, <<"alice">>))
    end, [<<>>, <<" ">>, <<255>>, binary:copy(<<"x">>, 4097)]),
    {ok, #{status := cancelled}} = loom_planner:cancel_intake(Planner, Id, <<"alice">>),
    ?assertEqual({error, intake_not_waiting}, loom_planner:answer_intake(Planner, Id, 1, <<"answer">>, <<"alice">>)),
    ?assertEqual(1, calls())
end).

failure_preserves_answer_without_automatic_retry_test() ->
    with_planner(#{adapter_options => #{mode => fail_after_answer}}, fun(Planner) ->
        {ok, #{intake_id := Id}} = loom_planner:plan_and_start(Planner, objective()),
        {ok, Failed = #{status := failed, answers := [_]}} =
            loom_planner:answer_intake(Planner, Id, 1, <<"answer">>, <<"alice">>),
        ?assertEqual({ok, Failed}, loom_planner:answer_intake(Planner, Id, 1, <<"answer">>, <<"alice">>)),
        ?assertEqual(2, calls())
    end).

resumption_refreshes_repository_and_preserves_preview_test() ->
    loom_repository_context_tests:with_repo(fun(Repo) ->
        with_planner(#{project_options => #{repo_path => Repo}}, fun(Planner) ->
            {ok, #{intake_id := Id, planning_context := #{baseline_revision := Old}}} = loom_planner:plan(Planner, objective()),
            loom_repository_context_tests:git(Repo, ["commit", "--allow-empty", "-m", "Advance while awaiting answer"]),
            {ok, #{status := planned, project_id := ProjectId, planning_context := #{baseline_revision := New}}} =
                loom_planner:answer_intake(Planner, Id, 1, <<"answer">>, <<"alice">>),
            ?assertNotEqual(Old, New),
            ?assertEqual({error, not_found}, loom_code_store:get(projects, ProjectId)),
            ?assertEqual(2, calls())
        end)
    end).

retention_limit_and_private_options_test() -> with_planner(#{max_intakes => 1,
    adapter_options => #{private_value => <<"private-option">>}}, fun(Planner) ->
    {ok, #{intake_id := Id}} = loom_planner:plan_and_start(Planner, objective()),
    {ok, View} = loom_intake:get(Id),
    ?assertEqual(nomatch, binary:match(iolist_to_binary(json:encode(View)), <<"private-option">>)),
    ?assertEqual({error, intake_limit_reached}, loom_planner:plan_and_start(Planner, objective())),
    ?assertEqual(1, length(loom_intake:list()))
end).

mixed_tasks_and_question_are_rejected_test() ->
    ?assertEqual({error, invalid_intake_clarification}, loom_intake:question((question())#{tasks => [task()]})),
    ?assertEqual({error, invalid_intake_clarification}, loom_intake:question(#{tasks => [], clarification => #{question => <<"?">>}})).

pending_intake_survives_planner_restart_test() -> with_planner(#{}, fun(Planner) ->
    {ok, #{intake_id := Id}} = loom_planner:plan(Planner, objective()),
    gen_server:stop(Planner),
    {ok, Replacement} = loom_planner:start_link(#{adapter => ?MODULE}),
    try
        {ok, #{status := planned}} = loom_planner:answer_intake(Replacement, Id, 1, <<"answer">>, <<"alice">>)
    after gen_server:stop(Replacement) end
end).

interrupted_resumption_is_not_replayed_test() ->
    with_planner(#{adapter_options => #{mode => block_after_answer}}, fun(Planner) ->
        {ok, #{intake_id := Id}} = loom_planner:plan_and_start(Planner, objective()),
        {Caller, CallerRef} = spawn_monitor(fun() ->
            try loom_planner:answer_intake(Planner, Id, 1, <<"answer">>, <<"alice">>) catch _:_ -> ok end
        end),
        receive intake_planner_blocked -> ok after 1000 -> error(planner_not_called) end,
        unlink(Planner), Ref = monitor(process, Planner), exit(Planner, kill),
        receive {'DOWN', Ref, process, Planner, _} -> ok after 1000 -> error(planner_still_alive) end,
        receive {'DOWN', CallerRef, process, Caller, _} -> ok after 1000 -> error(caller_still_alive) end,
        {ok, #{status := interrupted}} = loom_intake:get(Id),
        {ok, Replacement} = loom_planner:start_link(#{}),
        try
            {ok, #{status := interrupted}} = loom_planner:answer_intake(Replacement, Id, 1, <<"answer">>, <<"alice">>),
            ?assertEqual(2, calls())
        after gen_server:stop(Replacement) end
    end).

other_live_planner_cannot_claim_intake_test() -> with_planner(#{}, fun(Planner) ->
    {ok, #{intake_id := Id}} = loom_planner:plan(Planner, objective()),
    {ok, Other} = loom_planner:start_link(#{}),
    try
        ?assertEqual({error, intake_owned_by_other_planner},
            loom_planner:answer_intake(Other, Id, 1, <<"answer">>, <<"alice">>)),
        ?assertEqual(1, calls())
    after gen_server:stop(Other) end
end).

interrupted_startup_retains_candidate_project_id_test() ->
    with_planner(#{project_manager => ?MODULE, project_options => #{observer => self()}}, fun(Planner) ->
        {ok, #{intake_id := Id}} = loom_planner:plan_and_start(Planner, objective()),
        {Caller, CallerRef} = spawn_monitor(fun() ->
            try loom_planner:answer_intake(Planner, Id, 1, <<"answer">>, <<"alice">>) catch _:_ -> ok end
        end),
        ProjectId = receive {intake_starting_project, P} -> P after 1000 -> error(startup_not_reached) end,
        unlink(Planner), Ref = monitor(process, Planner), exit(Planner, kill),
        receive {'DOWN', Ref, process, Planner, _} -> ok after 1000 -> error(planner_still_alive) end,
        receive {'DOWN', CallerRef, process, Caller, _} -> ok after 1000 -> error(caller_still_alive) end,
        ?assertMatch({ok, #{status := interrupted, project_id := ProjectId}}, loom_intake:get(Id))
    end).

start_project(Project, _Tasks, Options) ->
    maps:get(observer, Options) ! {intake_starting_project, Project#project.id},
    receive unexpected_start -> {error, unexpected_start} end.

plan(Objective, Options) ->
    maps:get(observer, Options) ! intake_planner_called,
    case {maps:get(clarifications, Objective, []), maps:get(mode, Options, ask_once)} of
        {[], _} -> {ok, question()};
        {_, always_ask} -> {ok, question()};
        {_, fail_after_answer} -> {error, fixture_failure};
        {_, block_after_answer} ->
            maps:get(observer, Options) ! intake_planner_blocked,
            receive unexpected_resume -> {error, unexpected_resume} end;
        {[#{answer := Answer, answered_by := <<"alice">>}], _} ->
            ?assert(byte_size(Answer) > 0),
            ?assertEqual(supervised, maps:get(autonomy_level, Objective)),
            {ok, #{tasks => [task()]}}
    end.

question() -> #{tasks => [], clarification => #{question => <<"Keep existing behavior?">>,
                                               reason => <<"The objective leaves compatibility unspecified">>}}.
task() -> #{id => <<"root">>, title => <<"Implement">>, description => <<"Apply the clarified behavior">>,
            acceptance_criteria => [<<"Behavior matches the answer">>], dependencies => []}.
objective() -> <<"## Objective\nImplement the behavior.\n## Requested By\nteam\n"
                 "## Constraints\n- Keep compatibility\n## Non-goals\n- Deployment\n"
                 "## Acceptance Criteria\n- It works\n">>.
calls() -> calls(0).
calls(N) -> receive intake_planner_called -> calls(N + 1) after 0 -> N end.
with_planner(Options, Fun) ->
    application:set_env(loom_code_store, backend, loom_code_store_ets),
    ok = loom_code_store:init(), calls(),
    AdapterOptions = (maps:get(adapter_options, Options, #{}))#{observer => self()},
    {ok, Planner} = loom_planner:start_link(Options#{adapter => ?MODULE, adapter_options => AdapterOptions}),
    try Fun(Planner)
    after
        case is_process_alive(Planner) of true -> gen_server:stop(Planner); false -> ok end,
        ets:delete_all_objects(intakes), calls()
    end.
