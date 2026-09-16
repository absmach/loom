-module(loom_store_generic_tests).
-include_lib("eunit/include/eunit.hrl").
-include("loom_store.hrl").

ets_isolation_test() ->
    {ok, A} = loom_store:open(<<"one">>, ets),
    {ok, B} = loom_store:open(<<"two">>, ets),
    P = #project{id = <<"run">>},
    ok = loom_store:put(A, projects, P),
    ?assertEqual({ok, P}, loom_store:get(A, projects, <<"run">>)),
    ?assertEqual({error, not_found}, loom_store:get(B, projects, <<"run">>)),
    ?assertError({badkey, merges}, loom_store:list(A, merges)).

legacy_workflow_projection_test_() -> {timeout, 30, fun() ->
    _ = application:stop(mnesia),
    Previous = application:get_env(mnesia, dir),
    Dir = filename:join("/tmp", "loom-generic-upgrade-" ++ integer_to_list(erlang:unique_integer([positive]))),
    application:set_env(mnesia, dir, Dir),
    try
        {ok, Store} = loom_store:open(<<"existing-host">>),
        Context = #{workflow => #{definition => #{name => <<"existing workflow">>}}},
        %% Exact pre-extraction tuple shapes; no product header in the engine.
        OldProject = {project, <<"run">>, undefined, <<"host">>, supervised, completed, 123, Context, #{}},
        OldTask = {task, <<"step">>, <<"run">>, <<"first">>, undefined, [], [], normal, [], operation,
            undefined, #{max_attempts => 1}, undefined, undefined, undefined, [#{operation_result => #{output => 7}}],
            [], [], [], <<>>, completed, <<"host">>, supervised},
        OldExecution = {execution, <<"attempt">>, <<"run">>, <<"step">>, 1, completed, undefined,
            undefined, local, #{}, 1, 2, 3, 4, 2, 0, false, #{}, undefined, undefined,
            undefined, undefined, [], undefined, <<"log">>, #{}, undefined, #{answer => 7}},
        lists:foreach(fun({Table, Record}) ->
            ok = mnesia:dirty_write(loom_scoped_records, {loom_scoped_record,
                {<<"existing-host">>, Table, element(2, Record)}, {<<"existing-host">>, Table}, Record})
        end, [{projects, OldProject}, {tasks, OldTask}, {executions, OldExecution}]),
        Backup = filename:join(Dir, "before-extraction.backup"),
        ok = mnesia:backup(Backup),
        {ok, P} = loom_store:get(Store, projects, <<"run">>),
        ?assertEqual(#project{id = <<"run">>, requested_by = <<"host">>, status = completed, created_at = 123,
            planning_context = Context}, P),
        {ok, T} = loom_store:get(Store, tasks, <<"step">>),
        ?assertEqual(completed, T#task.status),
        ?assertEqual([#{operation_result => #{output => 7}}], T#task.execution_history),
        {ok, E} = loom_store:get(Store, executions, <<"attempt">>),
        ?assertEqual(<<"log">>, E#execution.output),
        ?assertEqual(2, E#execution.duration_ms),
        ?assertEqual(#{answer => 7}, E#execution.result),
        ?assertEqual([P], loom_store:list(Store, projects)),
        ?assert(filelib:is_file(Backup)),
        ok = loom_store:put(Store, tasks, T),
        ?assertEqual({ok, T}, loom_store:get(Store, tasks, <<"step">>)),
        ?assertError({unknown_table, merges}, loom_store:list(Store, merges))
    after
        application:stop(mnesia),
        case Previous of {ok, V} -> application:set_env(mnesia, dir, V); undefined -> application:unset_env(mnesia, dir) end,
        file:del_dir_r(Dir)
    end
end}.
