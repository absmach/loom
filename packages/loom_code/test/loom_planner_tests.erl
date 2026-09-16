-module(loom_planner_tests).

-include_lib("eunit/include/eunit.hrl").
-include("loom_code_store.hrl").

-export([plan/2]).

validates_and_builds_project_test() ->
    {ok, Planner} = loom_planner:start_link(#{adapter => ?MODULE, project_id => <<"project-1">>}),
    {ok, Result} = loom_planner:plan(Planner, objective_document()),
    Project = maps:get(project, Result),
    [First, Second] = maps:get(tasks, Result),
    ?assertEqual(<<"platform-team">>, Project#project.requested_by),
    ?assertEqual(<<"project-1/setup">>, First#task.id),
    ?assertEqual([<<"project-1/setup">>], Second#task.dependencies),
    ?assertEqual(supervised, Second#task.autonomy_level),
    gen_server:stop(Planner).

materializes_live_task_processes_test() ->
    application:set_env(loom_code_store, backend, loom_code_store_ets),
    ok = loom_code_store:init(),
    {ok, Planner} = loom_planner:start_link(#{adapter => ?MODULE, project_id => <<"project-live">>}),
    {ok, Result} = loom_planner:plan_and_start(Planner, objective_document()),
    ProjectSup = maps:get(project_sup, Result),
    Coordinator = find_child(ProjectSup, loom_code_project_coordinator),
    wait_until(fun() ->
        #{task_pids := Pids} = loom_code_project_coordinator:get_status(Coordinator),
        map_size(Pids) =:= 2
    end),
    SetupPid = loom_code_project_coordinator:get_task_pid(Coordinator, <<"project-live/setup">>),
    ?assert(is_process_alive(SetupPid)),
    EventTypes = [Event#event.type || Event <- loom_code_store:list_events(<<"project-live">>)],
    ?assert(lists:member(objective_intake_submitted, EventTypes)),
    ?assert(lists:member(plan_validated, EventTypes)),
    ok = gen_server:stop(ProjectSup, shutdown, 5000),
    wait_until(fun() -> not is_process_alive(ProjectSup) end),
    ?assert(is_process_alive(Planner)),
    gen_server:stop(Planner).

rejects_unknown_dependency_test() ->
    Graph = graph_with_dependencies([<<"missing">>], []),
    ?assertMatch(
        {error, {invalid_graph, [{unknown_dependencies, [<<"missing">>]}]}},
        loom_planner:validate_graph(Graph)
    ).

rejects_cycle_test() ->
    Graph = #{<<"tasks">> => [
        task(<<"a">>, [<<"b">>]),
        task(<<"b">>, [<<"a">>])
    ]},
    ?assertEqual({error, {invalid_graph, [cyclic_dependencies]}}, loom_planner:validate_graph(Graph)).

rejects_duplicate_ids_test() ->
    Graph = #{<<"tasks">> => [task(<<"a">>, []), task(<<"a">>, [])]},
    ?assertEqual(
        {error, {invalid_graph, [{duplicate_task_ids, [<<"a">>]}]}},
        loom_planner:validate_graph(Graph)
    ).

enforces_task_limit_test() ->
    {ok, Planner} = loom_planner:start_link(#{adapter => ?MODULE, max_tasks => 1}),
    ?assertMatch(
        {error, {resource_infeasible, #{task_count := 2, max_tasks := 1}}},
        loom_planner:plan(Planner, objective_document())
    ),
    gen_server:stop(Planner).

repository_context_reaches_planner_test() ->
    loom_repository_context_tests:with_repo(fun(Repo) ->
        {ok, Planner} = loom_planner:start_link(#{adapter => ?MODULE,
            adapter_options => #{inspect_repository => self()}, project_options => #{repo_path => Repo}}),
        try
            {ok, #{project := Project}} = loom_planner:plan(Planner, objective_document()),
            receive {repository_input, Context} ->
                ?assertEqual(maps:get(baseline_revision, Context), maps:get(baseline_revision, Project#project.planning_context)),
                ?assertMatch([#{path := <<"README.md">>, content := _}], maps:get(instructions, Context))
            after 1000 -> error(missing_context) end
        after gen_server:stop(Planner) end
    end).

rejects_repository_changed_while_planning_test() ->
    loom_repository_context_tests:with_repo(fun(Repo) ->
        {ok, Planner} = loom_planner:start_link(#{adapter => ?MODULE,
            adapter_options => #{advance_repository => Repo}, project_options => #{repo_path => Repo}}),
        try
            ?assertEqual({error, {repository_context_failed, repository_changed_during_planning}},
                loom_planner:plan(Planner, objective_document()))
        after gen_server:stop(Planner) end
    end).

plan(Objective, Options) ->
    case maps:find(inspect_repository, Options) of
        {ok, Parent} -> Parent ! {repository_input, maps:get(repository_context, Objective)};
        error -> ok
    end,
    case maps:find(advance_repository, Options) of
        {ok, Repo} -> loom_repository_context_tests:git(Repo, ["commit", "--allow-empty", "-m", "Concurrent change"]);
        error -> ok
    end,
    {ok, graph_with_dependencies([], [<<"setup">>])}.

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
    <<"## Objective\nBuild planner support.\n\n"
      "## Constraints\n- OTP only\n\n"
      "## Non-goals\n- UI\n\n"
      "## Acceptance Criteria\n- Tasks become live processes\n\n"
      "## Requested By\nplatform-team\n">>.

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
