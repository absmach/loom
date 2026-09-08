-module(loom_plan_tests).

-include_lib("eunit/include/eunit.hrl").
-include_lib("loom_store/include/loom_store.hrl").


validates_and_builds_project_test() ->
    {ok, Planner} = loom_plan_admission:start_link(#{project_id => <<"project-1">>}),
    {ok, Result} = loom_plan_admission:validate(Planner, objective_document()),
    Project = maps:get(project, Result),
    [First, Second] = maps:get(tasks, Result),
    ?assertEqual(<<"platform-team">>, Project#project.requested_by),
    ?assertEqual(<<"project-1/setup">>, First#task.id),
    ?assertEqual([<<"project-1/setup">>], Second#task.dependencies),
    ?assertEqual(supervised, Second#task.autonomy_level),
    gen_server:stop(Planner).

materializes_live_task_processes_test() ->
    application:set_env(loom_store, backend, loom_store_ets),
    ok = loom_store:init(),
    {ok, Planner} = loom_plan_admission:start_link(#{project_id => <<"project-live">>}),
    {ok, Result} = loom_plan_admission:submit(Planner, objective_document()),
    ProjectSup = maps:get(project_sup, Result),
    Coordinator = find_child(ProjectSup, loom_project_coordinator),
    wait_until(fun() ->
        #{task_pids := Pids} = loom_project_coordinator:get_status(Coordinator),
        map_size(Pids) =:= 2
    end),
    SetupPid = loom_project_coordinator:get_task_pid(Coordinator, <<"project-live/setup">>),
    ?assert(is_process_alive(SetupPid)),
    EventTypes = [Event#event.type || Event <- loom_store:list_events(<<"project-live">>)],
    ?assert(lists:member(plan_submitted, EventTypes)),
    ?assert(lists:member(plan_validated, EventTypes)),
    ok = gen_server:stop(ProjectSup, shutdown, 5000),
    wait_until(fun() -> not is_process_alive(ProjectSup) end),
    ?assert(is_process_alive(Planner)),
    gen_server:stop(Planner).

rejects_unknown_dependency_test() ->
    Graph = graph_with_dependencies([<<"missing">>], []),
    ?assertMatch(
        {error, {invalid_graph, [{unknown_dependencies, [<<"missing">>]}]}},
        loom_graph:validate_graph(Graph)
    ).

rejects_cycle_test() ->
    Graph = #{<<"tasks">> => [
        task(<<"a">>, [<<"b">>]),
        task(<<"b">>, [<<"a">>])
    ]},
    ?assertEqual({error, {invalid_graph, [cyclic_dependencies]}}, loom_graph:validate_graph(Graph)).

rejects_duplicate_ids_test() ->
    Graph = #{<<"tasks">> => [task(<<"a">>, []), task(<<"a">>, [])]},
    ?assertEqual(
        {error, {invalid_graph, [{duplicate_task_ids, [<<"a">>]}]}},
        loom_graph:validate_graph(Graph)
    ).

enforces_task_limit_test() ->
    {ok, Planner} = loom_plan_admission:start_link(#{max_tasks => 1}),
    ?assertMatch(
        {error, {resource_infeasible, #{task_count := 2, max_tasks := 1}}},
        loom_plan_admission:validate(Planner, objective_document())
    ),
    gen_server:stop(Planner).

graph_with_dependencies(FirstDeps, SecondDeps) ->
    #{<<"tasks">> => [task(<<"setup">>, FirstDeps), task(<<"feature">>, SecondDeps)]}.

task(Id, Dependencies) ->
    #{
        <<"id">> => Id,
        <<"title">> => <<"Task title">>,
        <<"description">> => <<"Task description">>,
        <<"acceptance_criteria">> => [<<"It works">>],
        <<"dependencies">> => Dependencies,
        <<"priority">> => <<"normal">>,
        <<"expected_files">> => []
    }.

objective_document() ->
    iolist_to_binary(json:encode((graph_with_dependencies([], [<<"setup">>]))#{
        <<"schema_version">> => 1, <<"revision">> => 1,
        <<"plan_id">> => <<"example">>, <<"objective">> => <<"Build support">>,
        <<"requested_by">> => <<"platform-team">>})).

find_child(Sup, Id) ->
    {Id, Pid, _, _} = lists:keyfind(Id, 1, supervisor:which_children(Sup)),
    Pid.

wait_until(Fun) -> wait_until(Fun, 100).
wait_until(_Fun, 0) -> erlang:error(wait_until_timeout);
wait_until(Fun, Attempts) ->
    case Fun() of
        true -> ok;
        false -> timer:sleep(10), wait_until(Fun, Attempts - 1)
    end.

rejects_malformed_envelopes_test() ->
    ?assertEqual({error, invalid_json}, loom_plan:build(<<"# Objective">>, #{})),
    ?assertEqual({error, duplicate_json_key}, loom_plan:decode(<<"{\"id\":1,\"id\":2}">>)),
    ?assertEqual({error, invalid_json}, loom_plan:decode(<<"{}{}">>)),
    ?assertEqual({error, plan_must_be_object}, loom_plan:decode(<<"[]">>)),
    ?assertEqual({error, plan_too_large}, loom_plan:decode(binary:copy(<<" ">>, 1048577))),
    {ok, P} = loom_plan:decode(objective_document()),
    lists:foreach(fun({Changed, Expected}) ->
        ?assertEqual(Expected, loom_plan:build(iolist_to_binary(json:encode(Changed)), #{}))
    end, [{P#{<<"schema_version">> => 2}, {error, unsupported_schema_version}},
          {P#{<<"revision">> => 2}, {error, initial_revision_must_be_one}},
          {P#{<<"model">> => <<"ignored?">>}, {error, {unsupported_plan_fields, [<<"model">>]}}}]).

replays_without_duplicate_projects_test() ->
    application:set_env(loom_store, backend, loom_store_ets),
    ok = loom_store:init(),
    {ok, Admission} = loom_plan_admission:start_link(#{}),
    {ok, P} = loom_plan:decode(objective_document()),
    Unique = P#{<<"plan_id">> => loom_store:next_id("replay")},
    Json = iolist_to_binary(json:encode(Unique)),
    try
        {ok, First} = loom_plan_admission:submit(Admission, Json),
        {ok, Replay} = loom_plan_admission:submit(Admission, Json),
        ?assertEqual(maps:get(project, First), maps:get(project, Replay)),
        ?assertEqual(true, maps:get(replayed, Replay)),
        Changed = iolist_to_binary(json:encode(Unique#{<<"objective">> => <<"Changed">>})),
        ?assertEqual({error, plan_identity_conflict}, loom_plan_admission:submit(Admission, Changed))
    after gen_server:stop(Admission) end.
