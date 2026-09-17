-module(loom_store_generic_tests).
-include_lib("eunit/include/eunit.hrl").
-include("loom_store.hrl").

abrupt_vm_recovery_test_() -> {timeout, 30, fun() ->
    Dir = filename:join("/tmp", "loom-abrupt-vm-" ++ integer_to_list(erlang:system_time(nanosecond))),
    try
        lists:foreach(fun(Mode) ->
            Port = open_port({spawn_executable, os:find_executable("erl")},
                [binary, exit_status, stderr_to_stdout, {args, ["+S", "2:2", "-noshell", "-pa",
                    filename:dirname(code:which(loom_store)), filename:dirname(code:which(loom_store_crash_fixture)),
                    "-s", "loom_store_crash_fixture", "run", "-extra", Dir, Mode]}]),
            ?assertEqual({0, <<>>}, child_result(Port, <<>>))
        end, ["commit", "interrupt", "verify"])
    after file:del_dir_r(Dir) end
end}.

child_result(Port, Output) ->
    receive
        {Port, {data, Bytes}} -> child_result(Port, <<Output/binary, Bytes/binary>>);
        {Port, {exit_status, Status}} -> {Status, Output}
    after 10000 -> port_close(Port), error({vm_timeout, Output}) end.

conditional_commits_test_() -> {timeout, 30, fun() ->
    {ok, Memory} = loom_store:open(<<"atomic">>, ets),
    atomic_checks(Memory),
    with_mnesia(fun() ->
        {ok, Disk} = loom_store:open(<<"atomic">>, mnesia),
        atomic_checks(Disk),
        ?assertMatch(#{durable := true, acknowledgement := local_sync_log}, loom_store:capabilities(Disk)),
        {ok, Other} = loom_store:open(<<"other">>, mnesia),
        ?assertEqual([], loom_store:list(Other, projects))
    end),
    ?assertMatch(#{durable := false}, loom_store:capabilities(Memory))
end}.

atomic_checks(Store) ->
    Original = #project{id = <<"race">>, status = active},
    ok = loom_store:put(Store, projects, Original),
    Parent = self(), Ref = make_ref(),
    Workers = [spawn_monitor(fun() ->
        receive go -> ok end,
        Result = loom_store:commit(Store, [{projects, <<"race">>, {ok, Original}}],
            [{projects, Original#project{status = Status}},
             {executions, #execution{id = atom_to_binary(Status), project_id = <<"race">>}}],
            [#event{project_id = <<"race">>, type = Status}]),
        Parent ! {Ref, Result}
    end) || Status <- [completed, cancelled]],
    [Pid ! go || {Pid, _} <- Workers],
    Results = [receive {Ref, Result} -> Result after 5000 -> error(race_timeout) end || _ <- Workers],
    ?assertEqual([ok, {error, conflict}], lists:sort(Results)),
    [receive {'DOWN', M, process, P, normal} -> ok after 5000 -> error(worker_timeout) end || {P, M} <- Workers],
    {ok, Winner} = loom_store:get(Store, projects, <<"race">>),
    [Event] = loom_store:list_events(Store, <<"race">>),
    [Intent] = loom_store:list(Store, executions),
    ?assertEqual(Winner#project.status, Event#event.type),
    ?assertEqual(atom_to_binary(Winner#project.status), Intent#execution.id),
    ?assertException(error, _, loom_store:transaction(Store, fun() ->
        loom_store:put(Store, projects, #project{id = <<"orphan">>}),
        loom_store:put(Store, executions, #execution{id = <<"orphan-intent">>}),
        loom_store:append_event(Store, #event{id = loom_store:next_event_id(Store), project_id = <<"orphan">>}),
        %% A callback failure after every staged write must roll them all back.
        error(injected_after_writes)
    end)),
    ?assertEqual({error, not_found}, loom_store:get(Store, projects, <<"orphan">>)),
    ?assertEqual({error, not_found}, loom_store:get(Store, executions, <<"orphan-intent">>)),
    ?assertEqual([], loom_store:list_events(Store, <<"orphan">>)),
    ?assertEqual(Event#event.id + 1, loom_store:next_event_id(Store)).

schema_upgrade_test_() -> {timeout, 30, fun() -> with_mnesia(fun() ->
    {ok, Store} = loom_store:open(<<"old-instance">>),
    %% Re-create the pre-versioned scoped layout, including a lagging counter.
    W = #{workflow => #{context => #{scope => #{tenant => <<"retained">>}}}},
    Old = {project, <<"run">>, undefined, <<"actor">>, supervised, completed, 123, W, #{}},
    ok = mnesia:dirty_write(loom_scoped_records, {loom_scoped_record,
        {<<"old-instance">>, projects, <<"run">>}, {<<"old-instance">>, projects}, Old}),
    ok = loom_store:put(Store, events, #event{id = 90, project_id = <<"run">>}),
    ok = loom_store:put(Store, executions, #execution{id = <<"execution-95">>, project_id = <<"run">>}),
    mnesia:dirty_delete(loom_scoped_schemas, <<"old-instance">>),
    {ok, Store} = loom_store:open(<<"old-instance">>),
    ?assertMatch([{loom_scoped_record, _, _, #project{planning_context = W}}],
        mnesia:dirty_read(loom_scoped_records, {<<"old-instance">>, projects, <<"run">>})),
    ?assertEqual(96, loom_store:next_event_id(Store)),
    ?assertEqual(1, length(filelib:wildcard(filename:join(mnesia:system_info(directory), "loom-before-schema-1-*.backup")))),
    {ok, Store} = loom_store:open(<<"old-instance">>),
    ?assertEqual(97, loom_store:next_event_id(Store)),
    mnesia:dirty_write(loom_scoped_schemas, {loom_scoped_schema, <<"old-instance">>, 999}),
    ?assertEqual({error, {unsupported_schema_version, 999}}, loom_store:open(<<"old-instance">>)),
    ?assertMatch({ok, #project{}}, loom_store:get(Store, projects, <<"run">>))
end) end}.

with_mnesia(Fun) ->
    _ = application:stop(mnesia),
    Previous = application:get_env(mnesia, dir),
    Dir = filename:join("/tmp", "loom-store-atomic-" ++ integer_to_list(erlang:system_time(nanosecond))),
    application:set_env(mnesia, dir, Dir),
    try Fun() after
        application:stop(mnesia),
        case Previous of {ok, V} -> application:set_env(mnesia, dir, V); undefined -> application:unset_env(mnesia, dir) end,
        file:del_dir_r(Dir)
    end.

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
