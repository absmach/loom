-module(loom_store_generic_tests).
-include_lib("eunit/include/eunit.hrl").
-include("loom_store.hrl").

capacity_schema_upgrade_test_() -> {timeout, 30, fun() -> with_mnesia(fun() ->
    Id = <<"capacity-upgrade">>, {ok, Store} = loom_store:open(Id),
    P = #project{id = <<"retained">>, status = completed},
    B = #bulk_command{id = <<"retained-receipt">>, data = #{version => 1}},
    ok = loom_store:put(Store, projects, P), ok = loom_store:put(Store, bulk_commands, B),
    ok = mnesia:dirty_write(loom_scoped_schemas, {loom_scoped_schema, Id, 4}),
    {ok, Store} = loom_store:open(Id),
    ?assertEqual([{loom_scoped_schema, Id, 9}], mnesia:dirty_read(loom_scoped_schemas, Id)),
    ?assertEqual({ok, P}, loom_store:get(Store, projects, P#project.id)),
    ?assertEqual({ok, B}, loom_store:get(Store, bulk_commands, B#bulk_command.id)),
    [Backup] = filelib:wildcard(filename:join(mnesia:system_info(directory), "loom-before-schema-9-*.backup")),
    {ok, Store} = loom_store:open(Id),
    ?assertEqual([Backup], filelib:wildcard(filename:join(mnesia:system_info(directory), "loom-before-schema-9-*.backup"))),
    {atomic, _} = mnesia:restore(Backup, [{default_op, recreate_tables}]),
    ?assertEqual([{loom_scoped_schema, Id, 4}], mnesia:dirty_read(loom_scoped_schemas, Id)),
    {ok, Store} = loom_store:open(Id),
    ?assertEqual([{loom_scoped_schema, Id, 9}], mnesia:dirty_read(loom_scoped_schemas, Id)),
    ?assertEqual({ok, P}, loom_store:get(Store, projects, P#project.id)),
    ?assertEqual({ok, B}, loom_store:get(Store, bulk_commands, B#bulk_command.id))
end) end}.

outstanding_schema_upgrade_test_() -> {timeout, 30, fun() -> with_mnesia(fun() ->
    Id = <<"outstanding-upgrade">>, {ok, Store} = loom_store:open(Id),
    Worker = #capacity_control{id = local_workers, data = #{version => 1, revision => 2, max_workers => 0}},
    Receipt = #capacity_control{id = {command, #{}, <<"worker-receipt">>}, data = #{version => 1}},
    ok = loom_store:put(Store, capacity_controls, Worker), ok = loom_store:put(Store, capacity_controls, Receipt),
    ok = mnesia:dirty_write(loom_scoped_schemas, {loom_scoped_schema, Id, 5}),
    {ok, Store} = loom_store:open(Id),
    ?assertEqual([{loom_scoped_schema, Id, 9}], mnesia:dirty_read(loom_scoped_schemas, Id)),
    ?assertEqual({ok, Worker}, loom_store:get(Store, capacity_controls, local_workers)),
    ?assertEqual({ok, Receipt}, loom_store:get(Store, capacity_controls, Receipt#capacity_control.id)),
    [Backup] = filelib:wildcard(filename:join(mnesia:system_info(directory), "loom-before-schema-9-*.backup")),
    {atomic, _} = mnesia:restore(Backup, [{default_op, recreate_tables}]),
    ?assertEqual([{loom_scoped_schema, Id, 5}], mnesia:dirty_read(loom_scoped_schemas, Id)),
    {ok, Store} = loom_store:open(Id),
    ?assertEqual({ok, Worker}, loom_store:get(Store, capacity_controls, local_workers)),
    ?assertEqual({ok, Receipt}, loom_store:get(Store, capacity_controls, Receipt#capacity_control.id))
end) end}.

budget_schema_upgrade_test_() -> {timeout, 30, fun() -> with_mnesia(fun() ->
    Id = <<"budget-upgrade">>, {ok, Store} = loom_store:open(Id),
    Outstanding = #capacity_control{id = outstanding_operations, data = #{version => 1, revision => 2, max_outstanding => 0}},
    Receipt = #capacity_control{id = {outstanding_command, #{}, <<"admission-receipt">>}, data = #{version => 1}},
    Charged = #execution{id = <<"charged">>, project_id = <<"retained">>, status = completed,
        result = #{budget_usage => 25, budget_receipt => <<"verified">>}},
    ok = loom_store:put(Store, capacity_controls, Outstanding),
    ok = loom_store:put(Store, capacity_controls, Receipt), ok = loom_store:put(Store, executions, Charged),
    ok = mnesia:dirty_write(loom_scoped_schemas, {loom_scoped_schema, Id, 6}),
    {ok, Store} = loom_store:open(Id),
    ?assertEqual([{loom_scoped_schema, Id, 9}], mnesia:dirty_read(loom_scoped_schemas, Id)),
    ?assertEqual({ok, Outstanding}, loom_store:get(Store, capacity_controls, outstanding_operations)),
    ?assertEqual({ok, Receipt}, loom_store:get(Store, capacity_controls, Receipt#capacity_control.id)),
    ?assertEqual({ok, Charged}, loom_store:get(Store, executions, Charged#execution.id)),
    [Backup] = filelib:wildcard(filename:join(mnesia:system_info(directory), "loom-before-schema-9-*.backup")),
    {atomic, _} = mnesia:restore(Backup, [{default_op, recreate_tables}]),
    ?assertEqual([{loom_scoped_schema, Id, 6}], mnesia:dirty_read(loom_scoped_schemas, Id)),
    {ok, Store} = loom_store:open(Id),
    ?assertEqual({ok, Outstanding}, loom_store:get(Store, capacity_controls, outstanding_operations)),
    ?assertEqual({ok, Receipt}, loom_store:get(Store, capacity_controls, Receipt#capacity_control.id)),
    ?assertEqual({ok, Charged}, loom_store:get(Store, executions, Charged#execution.id))
end) end}.

schedule_schema_upgrade_test_() -> {timeout, 30, fun() -> with_mnesia(fun() ->
    Id = <<"schedule-upgrade">>, {ok, Store} = loom_store:open(Id),
    Budget = #capacity_control{id = operation_budget, data = #{version => 1, revision => 3, budget_microunits => 42}},
    ok = loom_store:put(Store, capacity_controls, Budget),
    ok = mnesia:dirty_write(loom_scoped_schemas, {loom_scoped_schema, Id, 7}),
    {ok, Store} = loom_store:open(Id),
    ?assertEqual([{loom_scoped_schema, Id, 9}], mnesia:dirty_read(loom_scoped_schemas, Id)),
    ?assertEqual({ok, Budget}, loom_store:get(Store, capacity_controls, operation_budget)),
    Schedule = #workflow_schedule{id = {#{}, <<"schedule">>}, data = #{version => 1}},
    Receipt = #schedule_command{id = {#{}, <<"create">>}, data = #{version => 1}},
    Occurrence = #schedule_occurrence{id = {Schedule#workflow_schedule.id, 1}, data = #{version => 1}},
    lists:foreach(fun({Table, Record}) -> ok = loom_store:put(Store, Table, Record),
        ?assertEqual({ok, Record}, loom_store:get(Store, Table, element(2, Record))) end,
        [{workflow_schedules, Schedule}, {schedule_commands, Receipt}, {schedule_occurrences, Occurrence}]),
    [Backup] = filelib:wildcard(filename:join(mnesia:system_info(directory), "loom-before-schema-9-*.backup")),
    {atomic, _} = mnesia:restore(Backup, [{default_op, recreate_tables}]),
    ?assertEqual([{loom_scoped_schema, Id, 7}], mnesia:dirty_read(loom_scoped_schemas, Id)),
    {ok, Store} = loom_store:open(Id),
    ?assertEqual({ok, Budget}, loom_store:get(Store, capacity_controls, operation_budget)),
    ?assertEqual([], loom_store:list(Store, workflow_schedules))
end) end}.

attempt_report_schema_upgrade_test_() -> {timeout, 30, fun() -> with_mnesia(fun() ->
    Id = <<"report-upgrade">>, {ok, Store} = loom_store:open(Id),
    Legacy = #activity{id = <<"attempt">>, data = #{entries => [], measurement => #{status => unknown, counters => []}}},
    ok = loom_store:put(Store, activity, Legacy),
    ok = mnesia:dirty_write(loom_scoped_schemas, {loom_scoped_schema, Id, 8}),
    {ok, Store} = loom_store:open(Id),
    ?assertEqual([{loom_scoped_schema, Id, 9}], mnesia:dirty_read(loom_scoped_schemas, Id)),
    ?assertEqual({ok, Legacy}, loom_store:get(Store, activity, Legacy#activity.id)),
    Backups = filelib:wildcard(filename:join(mnesia:system_info(directory), "loom-before-schema-9-*.backup")),
    ?assert(Backups =/= []),
    {ok, Store} = loom_store:open(Id),
    ?assertEqual(Backups, filelib:wildcard(filename:join(mnesia:system_info(directory), "loom-before-schema-9-*.backup")))
end) end}.

scoped_event_selection_test_() -> {timeout, 15, fun() -> with_mnesia(fun() ->
    {ok, A} = loom_store:open(<<"events-a">>),
    {ok, B} = loom_store:open(<<"events-b">>),
    First = #event{id = 3, project_id = <<"watched">>, payload = #{data => <<"first">>}},
    Second = First#event{id = 8},
    ok = loom_store:append_event(A, Second),
    ok = loom_store:append_event(A, First),
    ok = loom_store:append_event(A, First#event{id = 5, project_id = <<"other">>}),
    ok = loom_store:append_event(B, First#event{id = 6}),
    ?assertEqual([First, Second], loom_store:list_events(A, <<"watched">>)),
    ?assertEqual([], loom_store:list_events(A, <<"missing">>)),
    ok = loom_store:transaction(A, fun() ->
        ok = loom_store:delete(A, events, First#event.id),
        Third = First#event{id = 10},
        ok = loom_store:append_event(A, Third),
        ?assertEqual([Second, Third], loom_store:list_events(A, <<"watched">>)),
        ok
    end)
end) end}.

shared_read_snapshots_test_() -> {timeout, 15, fun() -> with_mnesia(fun() ->
    {ok, Store} = loom_store:open(<<"shared-readers">>),
    P = #project{id = <<"shared">>, status = active},
    ok = loom_store:put(Store, projects, P), Parent = self(),
    Reader = fun() -> spawn_monitor(fun() ->
        loom_store:read_transaction(Store, fun() ->
            ?assertEqual({ok, P}, loom_store:get(Store, projects, P#project.id)),
            Parent ! {reading, self()},
            receive finish_read -> ok after 5000 -> error(reader_timeout) end,
            ?assertEqual({ok, P}, loom_store:get(Store, projects, P#project.id))
        end)
    end) end,
    {A, AM} = Reader(),
    receive {reading, A} -> ok after 2000 -> error(first_reader_timeout) end,
    {B, BM} = Reader(),
    %% B enters while A holds its coherent snapshot, without exclusive locks.
    receive {reading, B} -> ok after 2000 -> error(readers_serialized) end,
    {Writer, WM} = spawn_monitor(fun() ->
        Parent ! writer_started,
        ok = loom_store:put(Store, projects, P#project{status = completed}),
        Parent ! writer_finished
    end),
    receive writer_started -> ok after 2000 -> error(writer_timeout) end,
    receive writer_finished -> error(snapshot_not_locked) after 100 -> ok end,
    A ! finish_read, B ! finish_read,
    [receive {'DOWN', M, process, Pid, normal} -> ok after 5000 -> error(reader_failed) end
        || {Pid, M} <- [{A, AM}, {B, BM}]],
    receive writer_finished -> ok after 5000 -> error(writer_blocked) end,
    receive {'DOWN', WM, process, Writer, normal} -> ok after 5000 -> error(writer_failed) end,
    ?assertEqual({ok, P#project{status = completed}}, loom_store:get(Store, projects, P#project.id))
end) end}.

read_snapshot_scope_test_() -> {timeout, 15, fun() -> with_mnesia(fun() ->
    {ok, Store} = loom_store:open(<<"read-scope">>), P = #project{id = <<"scope">>},
    ok = loom_store:put(Store, projects, P),
    Mutations = [fun() -> loom_store:put(Store, projects, P#project{status = failed}) end,
        fun() -> loom_store:delete(Store, projects, P#project.id) end,
        fun() -> loom_store:next_event_id(Store) end],
    lists:foreach(fun(Mutate) ->
        ?assertException(error, _, loom_store:read_transaction(Store, Mutate)),
        ?assertEqual({ok, P}, loom_store:get(Store, projects, P#project.id)),
        %% An exception/retry must not leave read mode on the calling process.
        ok = loom_store:put(Store, projects, P)
    end, Mutations),
    ok = loom_store:transaction(Store, fun() ->
        ?assertEqual({ok, P}, loom_store:read_transaction(Store,
            fun() -> loom_store:get(Store, projects, P#project.id) end)),
        loom_store:put(Store, projects, P#project{status = completed})
    end),
    ?assertEqual({ok, P#project{status = completed}}, loom_store:get(Store, projects, P#project.id))
end) end}.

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

restore_schema_upgrade_test_() -> {timeout, 30, fun() -> with_mnesia(fun() ->
    {ok, Store} = loom_store:open(<<"restore-upgrade">>),
    {ok, Other} = loom_store:open(<<"restore-untouched">>),
    OtherProject = #project{id = <<"same-id">>, status = completed},
    ok = loom_store:put(Other, projects, OtherProject),
    Context = #{workflow => #{context => #{scope => #{tenant => <<"retained">>}},
        commands => #{<<"accepted">> => #{digest => <<"original">>, reply => accepted}}, revision => 7}},
    Old = {project, <<"same-id">>, undefined, <<"actor">>, supervised, completed, 123, Context, #{}},
    Row = {loom_scoped_record, {<<"restore-upgrade">>, projects, <<"same-id">>},
        {<<"restore-upgrade">>, projects}, Old},
    ok = mnesia:dirty_write(loom_scoped_records, Row),
    ok = loom_store:put(Store, events, #event{id = 900, project_id = <<"same-id">>}),
    ok = loom_store:put(Store, executions, #execution{id = <<"execution-905">>, project_id = <<"same-id">>}),
    mnesia:dirty_delete(loom_scoped_schemas, <<"restore-upgrade">>),
    Dir = mnesia:system_info(directory),
    Backup = filename:join(Dir, "quiescent-v0.backup"),
    ok = mnesia:backup(Backup),
    %% Prove actual rollback from a backup, not simply reading existing files.
    {ok, Store} = loom_store:open(<<"restore-upgrade">>),
    ok = loom_store:delete(Store, projects, <<"same-id">>),
    {atomic, _} = mnesia:restore(Backup, [{default_op, recreate_tables}]),
    ok = mnesia:wait_for_tables([loom_scoped_records, loom_scoped_counters, loom_scoped_schemas], 10000),
    ?assertEqual([Row], mnesia:dirty_read(loom_scoped_records, {<<"restore-upgrade">>, projects, <<"same-id">>})),
    ?assertEqual([], mnesia:dirty_read(loom_scoped_schemas, <<"restore-upgrade">>)),
    {ok, Store} = loom_store:open(<<"restore-upgrade">>),
    ?assertMatch({ok, #project{planning_context = Context, status = completed}}, loom_store:get(Store, projects, <<"same-id">>)),
    ?assertEqual(906, loom_store:next_event_id(Store)),
    ?assertEqual({ok, OtherProject}, loom_store:get(Other, projects, <<"same-id">>)),
    ?assertEqual(2, length(filelib:wildcard(filename:join(Dir, "loom-before-schema-1-*.backup")))),
    %% Restoring a future version must not bypass the fail-closed version check.
    ok = mnesia:dirty_write(loom_scoped_schemas, {loom_scoped_schema, <<"restore-upgrade">>, 999}),
    Future = filename:join(Dir, "future.backup"), ok = mnesia:backup(Future),
    ok = mnesia:dirty_write(loom_scoped_schemas, {loom_scoped_schema, <<"restore-upgrade">>, 4}),
    {atomic, _} = mnesia:restore(Future, [{default_op, recreate_tables}]),
    ?assertEqual({error, {unsupported_schema_version, 999}}, loom_store:open(<<"restore-upgrade">>)),
    ?assertMatch({ok, #project{planning_context = Context}}, loom_store:get(Store, projects, <<"same-id">>)),
    ?assertEqual({ok, OtherProject}, loom_store:get(Other, projects, <<"same-id">>))
end) end}.

workflow_index_test_() -> {timeout, 30, fun() ->
    {ok, Memory} = loom_store:open(<<"range-memory">>, ets), index_checks(Memory),
    with_mnesia(fun() ->
        {ok, Disk} = loom_store:open(<<"range-disk">>), index_checks(Disk),
        {ok, Other} = loom_store:open(<<"range-other">>),
        ?assertEqual({ok, []}, loom_store:workflow_range(Other, #{tenant => <<"a">>}, 0, 9999, 1))
    end)
end}.
index_checks(Store) ->
    Scope = #{tenant => <<"a">>},
    A = indexed_project(<<"a">>, Scope, 10), B = indexed_project(<<"b">>, Scope, 10),
    C = indexed_project(<<"c">>, Scope, 20),
    [ok = loom_store:put(Store, projects, P) || P <- [A, B, C,
        indexed_project(<<"foreign">>, #{tenant => <<"b">>}, 15)]],
    ?assertEqual({ok, [C, B, A]}, loom_store:workflow_range(Store, Scope, 10, 21, 3)),
    ?assertEqual({error, query_limit_exceeded}, loom_store:workflow_range(Store, Scope, 10, 21, 2)),
    ?assertEqual({ok, [B, A]}, loom_store:workflow_range(Store, Scope, 10, 20, 2)),
    ?assertEqual({ok, []}, loom_store:workflow_range(Store, Scope, 11, 20, 1)),
    ?assertException(error, _, loom_store:transaction(Store, fun() ->
        loom_store:put(Store, projects, indexed_project(<<"a">>, Scope, 30)),
        loom_store:delete(Store, projects, <<"c">>), error(rollback_index)
    end)),
    ?assertEqual({ok, [C, B, A]}, loom_store:workflow_range(Store, Scope, 10, 21, 3)),
    Moved = indexed_project(<<"a">>, #{tenant => <<"b">>}, 30),
    ok = loom_store:put(Store, projects, Moved),
    ok = loom_store:put(Store, projects, B#project{status = failed}),
    ok = loom_store:delete(Store, projects, <<"c">>),
    ?assertEqual({ok, [B#project{status = failed}]}, loom_store:workflow_range(Store, Scope, 0, 99, 1)),
    ?assertEqual({ok, [Moved]}, loom_store:workflow_range(Store, #{tenant => <<"b">>}, 30, 31, 1)).
indexed_project(Id, Scope, Time) -> #project{id = Id, status = completed,
    planning_context = #{workflow => #{created_at => Time, context => #{scope => Scope}}}}.

workflow_index_upgrade_restore_test_() -> {timeout, 30, fun() -> with_mnesia(fun() ->
    {ok, Store} = loom_store:open(<<"index-upgrade">>),
    Scope = #{tenant => <<"a">>}, P = indexed_project(<<"retained">>, Scope, 123),
    ok = loom_store:put(Store, projects, P),
    %% An actual schema-1 backup has no index table. Restore it over newer data.
    {atomic, ok} = mnesia:delete_table(loom_workflow_index),
    ok = mnesia:dirty_write(loom_scoped_schemas, {loom_scoped_schema, <<"index-upgrade">>, 1}),
    Backup = filename:join(mnesia:system_info(directory), "schema-1.backup"),
    ok = mnesia:backup(Backup),
    {ok, Store} = loom_store:open(<<"index-upgrade">>),
    ?assertMatch(#{schema_version := 9}, loom_store:capabilities(Store)),
    ?assertEqual({ok, [P]}, loom_store:workflow_range(Store, Scope, 123, 124, 1)),
    ?assertEqual(1, length(filelib:wildcard(filename:join(mnesia:system_info(directory), "loom-before-schema-2-*.backup")))),
    ok = loom_store:delete(Store, projects, P#project.id),
    {atomic, _} = mnesia:restore(Backup, [{default_op, recreate_tables}]),
    {ok, Store} = loom_store:open(<<"index-upgrade">>),
    ?assertEqual({ok, [P]}, loom_store:workflow_range(Store, Scope, 123, 124, 1)),
    ?assertEqual(2, length(filelib:wildcard(filename:join(mnesia:system_info(directory), "loom-before-schema-2-*.backup")))),
    %% Missing derived data in a schema-2 restore must not appear as zero runs.
    ok = mnesia:dirty_delete(loom_workflow_index, {<<"index-upgrade">>, ready}),
    ?assertEqual({error, incomplete_workflow_index}, loom_store:open(<<"index-upgrade">>))
end) end}.

execution_index_test_() -> {timeout, 30, fun() ->
    {ok, Memory} = loom_store:open(<<"execution-memory">>, ets), execution_index_checks(Memory),
    with_mnesia(fun() ->
        {ok, Disk} = loom_store:open(<<"execution-disk">>), execution_index_checks(Disk),
        {ok, Other} = loom_store:open(<<"execution-other">>),
        ?assertEqual({ok, []}, loom_store:workflow_executions(Other, [<<"a">>, <<"b">>], 10))
    end)
end}.
execution_index_checks(Store) ->
    A = #execution{id = <<"one">>, project_id = <<"a">>, status = queued},
    B = #execution{id = <<"two">>, project_id = <<"a">>, status = uncertain},
    C = #execution{id = <<"three">>, project_id = <<"b">>, status = completed},
    Foreign = #execution{id = <<"private">>, project_id = <<"other">>},
    [ok = loom_store:put(Store, executions, E) || E <- [A, B, C, Foreign]],
    ?assertEqual({ok, [A, B, C]}, loom_store:workflow_executions(Store, [<<"b">>, <<"a">>, <<"a">>], 3)),
    ?assertEqual({error, query_limit_exceeded}, loom_store:workflow_executions(Store, [<<"a">>, <<"b">>], 2)),
    ?assertEqual({ok, [C]}, loom_store:workflow_executions(Store, [<<"b">>], 1)),
    ?assertEqual({ok, []}, loom_store:workflow_executions(Store, [<<"missing">>], 1)),
    ?assertException(error, _, loom_store:transaction(Store, fun() ->
        loom_store:put(Store, executions, A#execution{project_id = <<"b">>}),
        loom_store:delete(Store, executions, B#execution.id), error(rollback_execution_index)
    end)),
    ?assertEqual({ok, [A, B]}, loom_store:workflow_executions(Store, [<<"a">>], 2)),
    Moved = A#execution{project_id = <<"b">>, status = completed},
    ok = loom_store:put(Store, executions, Moved),
    ok = loom_store:put(Store, executions, C#execution{status = uncertain}),
    ok = loom_store:delete(Store, executions, B#execution.id),
    ?assertEqual({ok, []}, loom_store:workflow_executions(Store, [<<"a">>], 1)),
    ?assertEqual({ok, [Moved, C#execution{status = uncertain}]}, loom_store:workflow_executions(Store, [<<"b">>], 2)).

execution_index_upgrade_restore_test_() -> {timeout, 30, fun() -> with_mnesia(fun() ->
    Instance = <<"execution-upgrade">>, {ok, Store} = loom_store:open(Instance),
    P = indexed_project(<<"retained">>, #{tenant => <<"a">>}, 1000),
    E = #execution{id = <<"retained-attempt">>, project_id = P#project.id, status = uncertain,
        result = #{intent => #{operation_id => <<"stable-operation">>}}},
    ok = loom_store:put(Store, projects, P), ok = loom_store:put(Store, executions, E),
    Counter = loom_store:next_event_id(Store),
    {atomic, ok} = mnesia:delete_table(loom_execution_index),
    ok = mnesia:dirty_write(loom_scoped_schemas, {loom_scoped_schema, Instance, 2}),
    Dir = mnesia:system_info(directory), Backup = filename:join(Dir, "schema-2.backup"),
    ok = mnesia:backup(Backup),
    {ok, Store} = loom_store:open(Instance),
    ?assertMatch(#{schema_version := 9}, loom_store:capabilities(Store)),
    ?assertEqual({ok, [E]}, loom_store:workflow_executions(Store, [P#project.id], 1)),
    ?assertEqual({ok, [P]}, loom_store:workflow_range(Store, #{tenant => <<"a">>}, 1000, 1001, 1)),
    ?assertEqual(1, length(filelib:wildcard(filename:join(Dir, "loom-before-schema-3-*.backup")))),
    ok = loom_store:delete(Store, executions, E#execution.id),
    {atomic, _} = mnesia:restore(Backup, [{default_op, recreate_tables}]),
    {ok, Store} = loom_store:open(Instance),
    ?assertEqual({ok, [E]}, loom_store:workflow_executions(Store, [P#project.id], 1)),
    ?assertEqual(Counter + 1, loom_store:next_event_id(Store)),
    ?assertEqual(2, length(filelib:wildcard(filename:join(Dir, "loom-before-schema-3-*.backup")))),
    ok = mnesia:dirty_delete(loom_execution_index, {Instance, ready}),
    ?assertEqual({error, incomplete_execution_index}, loom_store:open(Instance))
end) end}.

finish_index_test_() -> {timeout, 30, fun() ->
    {ok, Memory} = loom_store:open(<<"finish-memory">>, ets), finish_index_checks(Memory),
    with_mnesia(fun() ->
        {ok, Disk} = loom_store:open(<<"finish-disk">>), finish_index_checks(Disk),
        {ok, Other} = loom_store:open(<<"finish-other">>),
        ?assertEqual({ok, []}, loom_store:workflow_finishes(Other, #{tenant => <<"a">>}, [completed], 10, 21, 1))
    end)
end}.
finish_index_checks(Store) ->
    Scope = #{tenant => <<"a">>},
    A = finished_project(<<"a">>, Scope, completed, 10),
    B = finished_project(<<"b">>, Scope, completed, 20),
    Unknown = finished_project(<<"unknown">>, Scope, completed, null),
    [ok = loom_store:put(Store, projects, P) || P <- [A, B, Unknown,
        finished_project(<<"foreign">>, #{tenant => <<"b">>}, completed, 10),
        finished_project(<<"suspended">>, Scope, suspended, 10)]],
    ?assertEqual({ok, [A, B, Unknown]}, loom_store:workflow_finishes(Store, Scope, [completed], 10, 21, 3)),
    ?assertEqual({ok, [A, Unknown]}, loom_store:workflow_finishes(Store, Scope, [completed], 10, 20, 2)),
    ?assertEqual({error, query_limit_exceeded}, loom_store:workflow_finishes(Store, Scope, [completed], 10, 21, 2)),
    ?assertEqual({ok, [Unknown]}, loom_store:workflow_finishes(Store, Scope, [completed], 21, 22, 1)),
    ?assertException(error, _, loom_store:transaction(Store, fun() ->
        loom_store:put(Store, projects, finished_project(<<"a">>, Scope, failed, 30)),
        loom_store:delete(Store, projects, B#project.id), error(rollback_finish_index)
    end)),
    ?assertEqual({ok, [A, B, Unknown]}, loom_store:workflow_finishes(Store, Scope, [completed], 10, 21, 3)),
    Moved = finished_project(<<"a">>, #{tenant => <<"b">>}, failed, 30),
    ok = loom_store:put(Store, projects, Moved),
    ok = loom_store:put(Store, projects, finished_project(<<"unknown">>, Scope, active, undefined)),
    ok = loom_store:delete(Store, projects, B#project.id),
    ?assertEqual({ok, []}, loom_store:workflow_finishes(Store, Scope, [completed], 0, 99, 1)),
    ?assertEqual({ok, [Moved]}, loom_store:workflow_finishes(Store, #{tenant => <<"b">>}, [failed], 30, 31, 1)).
finished_project(Id, Scope, Status, Time) ->
    #project{id = Id, status = Status,
        planning_context = #{workflow => #{created_at => 1, finished_at => Time, context => #{scope => Scope}}}}.

finish_index_upgrade_restore_test_() -> {timeout, 30, fun() -> with_mnesia(fun() ->
    Instance = <<"finish-upgrade">>, Scope = #{tenant => <<"a">>},
    {ok, Store} = loom_store:open(Instance),
    P = finished_project(<<"retained">>, Scope, completed, 1000),
    U = finished_project(<<"unknown">>, Scope, failed, -1),
    ok = loom_store:put(Store, projects, P), ok = loom_store:put(Store, projects, U),
    Counter = loom_store:next_event_id(Store),
    %% Restore a real schema-3 backup with no finish table over newer records.
    {atomic, ok} = mnesia:delete_table(loom_finish_index),
    ok = mnesia:dirty_write(loom_scoped_schemas, {loom_scoped_schema, Instance, 3}),
    Dir = mnesia:system_info(directory), Backup = filename:join(Dir, "schema-3.backup"),
    ok = mnesia:backup(Backup),
    {ok, Store} = loom_store:open(Instance),
    ?assertMatch(#{schema_version := 9}, loom_store:capabilities(Store)),
    ?assertEqual({ok, [P, U]}, loom_store:workflow_finishes(Store, Scope, [completed, failed], 1000, 1001, 2)),
    ?assertEqual(1, length(filelib:wildcard(filename:join(Dir, "loom-before-schema-4-*.backup")))),
    ok = loom_store:delete(Store, projects, P#project.id),
    {atomic, _} = mnesia:restore(Backup, [{default_op, recreate_tables}]),
    {ok, Store} = loom_store:open(Instance),
    ?assertEqual({ok, [P, U]}, loom_store:workflow_finishes(Store, Scope, [completed, failed], 1000, 1001, 2)),
    ?assertEqual(Counter + 1, loom_store:next_event_id(Store)),
    ?assertEqual(2, length(filelib:wildcard(filename:join(Dir, "loom-before-schema-4-*.backup")))),
    ok = mnesia:dirty_delete(loom_finish_index, {Instance, ready}),
    ?assertEqual({error, incomplete_finish_index}, loom_store:open(Instance))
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
