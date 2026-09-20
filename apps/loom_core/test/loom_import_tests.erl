-module(loom_import_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("loom_store/include/loom_store.hrl").
-export([seed/0, context/0, options/0, execute/2, authorize/4, legacy/2, tables/0]).

import_recovery_test_() -> {timeout, 30, fun() -> with_mnesia(fun() ->
    {Done, Active, Command} = seed(),
    Before = loom_store_import:snapshot(),
    {ok, Preview} = loom_import:preview(<<"imported">>, scope()),
    ?assertEqual(Before, loom_store_import:snapshot()),
    ?assertNot(lists:member(loom_scoped_records, mnesia:system_info(tables))),
    ?assertMatch(#{counter_floor := 900, counts := #{projects := 2, executions := 2}}, Preview),
    ?assertEqual(nomatch, binary:match(term_to_binary(Preview), <<"private-receipt">>)),
    {ok, Other} = loom_store:open(<<"other">>),
    Sentinel = #project{id = <<"unrelated">>, status = completed},
    loom_store:put(Other, projects, Sentinel),
    {ok, Receipt} = loom_import:apply(<<"imported">>, scope(), maps:get(digest, Preview)),
    ?assert(filelib:is_file(binary_to_list(maps:get(backup_path, Receipt)))),
    ?assertEqual(Before, loom_store_import:snapshot()),
    {ok, Store} = loom_store:open(<<"imported">>),
    ?assertEqual({ok, Done}, loom_store:get(Store, projects, Done#project.id)),
    ?assertEqual({ok, Active}, loom_store:get(Store, projects, Active#project.id)),
    ?assertEqual(loom_store_mnesia:list(cost_ledger), loom_store:list(Store, cost_ledger)),
    ?assertEqual(loom_store_mnesia:list(activity), loom_store:list(Store, activity)),
    ?assertEqual(901, loom_store:next_event_id(Store)),
    ?assertEqual([Sentinel], loom_store:list(Other, projects)),
    {ok, I} = loom_instance:start_link(options()), unlink(I),
    try
        ok = gen_server:call(loom_instance:service(I, loom_instance_recovery), ready),
        %% Wait for queued coordinator bootstrap before comparing immutable replay.
        {ok, Sup} = loom_project_sup_sup:project_pid(loom_instance:service(I, loom_project_sup_sup), Active#project.id),
        {loom_project_coordinator, Coordinator, _, _} = lists:keyfind(loom_project_coordinator, 1, supervisor:which_children(Sup)),
        _ = loom_project_coordinator:get_status(Coordinator),
        {ok, Complete} = loom_query:get(I, context(), query(Done#project.id)),
        ?assertEqual(completed, maps:get(status, Complete)),
        ?assertMatch({ok, #{complete := false, unplaced_terminal_count := 1, summary := #{total := 0}}},
            loom_query:history(I, context(), #{schema_version => 1, from_unix_ms => 0,
                before_unix_ms => 9007199254740991, bucket_ms => 9007199254740991})),
        {ok, Suspended} = loom_query:get(I, context(), query(Active#project.id)),
        ?assertEqual(suspended, maps:get(status, Suspended)),
        ?assertMatch({ok, #{total := 2, execution := #{outstanding_reservations := #{status := available,
            held := 1, released := 1, total_attempts := 2}}}}, loom_query:aggregate(I, context(), #{schema_version => 1,
            created_from_unix_ms => 0, created_before_unix_ms => 9007199254740991, include_execution => true})),
        ?assertEqual(maps:get(deadline, loom_workflow:metadata(Active)), maps:get(deadline_unix_ms, Suspended)),
        [Step] = maps:get(steps, Suspended), [Attempt] = maps:get(attempts, Step),
        ?assertEqual(uncertain, maps:get(status, Attempt)),
        ?assertMatch(#{status := reserved, reserved_microunits := 60}, maps:get(budget, Attempt)),
        ?assertEqual({ok, #{schema_version => 1, workflow_id => Done#project.id}}, loom_control:submit(I, context(), Command)),
        Resume = resume_command(Active#project.id),
        ?assertMatch({ok, #{accepted := true}}, loom_control:resume(I, context(), Resume)),
        OtherContext = (context())#{scope => (scope())#{tenant => <<"stranger">>}},
        ?assertMatch({error, #{code := not_found}}, loom_query:get(I, OtherContext, query(Done#project.id))),
        Revoked = (context())#{actor => #{id => <<"revoked">>, authority_ref => <<"revoked">>}},
        ?assertMatch({error, #{code := forbidden}}, loom_query:get(I, Revoked, query(Done#project.id))),
        ?assertMatch({error, #{code := forbidden}}, loom_control:resume(I, Revoked, Resume)),
        ?assertEqual([], mnesia:dirty_read(loom_import_host_fixture, invoked)),
        {ok, Original} = loom_import:apply(<<"imported">>, scope(), maps:get(digest, Preview)),
        ?assertEqual(Receipt, Original),
        {ok, StillSuspended} = loom_query:get(I, context(), query(Active#project.id)),
        ?assertEqual(Suspended, StillSuspended),
        mnesia:dirty_write(loom_scoped_schemas, {loom_scoped_schema, <<"imported">>, 999}),
        ?assertEqual({error, unsupported_target_schema}, loom_import:apply(<<"imported">>, scope(), maps:get(digest, Preview))),
        mnesia:dirty_write(loom_scoped_schemas, {loom_scoped_schema, <<"imported">>, 5}),
        mnesia:dirty_delete(loom_finish_index, {<<"imported">>, ready}),
        ?assertEqual({error, incomplete_target}, loom_import:apply(<<"imported">>, scope(), maps:get(digest, Preview))),
        mnesia:dirty_write(loom_finish_index, {loom_finish_index, {<<"imported">>, ready}, 4}),
        mnesia:dirty_delete(loom_execution_index, {<<"imported">>, ready}),
        ?assertEqual({error, incomplete_target}, loom_import:apply(<<"imported">>, scope(), maps:get(digest, Preview))),
        ?assertEqual(1, length(filelib:wildcard(filename:join(mnesia:system_info(directory), "loom-before-standalone-import-*.backup"))))
    after gen_server:stop(I) end
end) end}.

backup_and_source_recheck_test_() -> {timeout, 30, fun() -> with_mnesia(fun() ->
    {Done, _, _} = seed(), Snapshot = loom_store_import:snapshot(),
    {ok, Summary} = loom_import:preview(<<"imported">>, scope()),
    Dir = mnesia:system_info(directory), Moved = Dir ++ "-moved",
    ok = file:rename(Dir, Moved),
    try ?assertEqual({error, backup_failed}, loom_import:apply(<<"imported">>, scope(), maps:get(digest, Summary)))
    after ok = file:rename(Moved, Dir) end,
    ?assertNot(lists:member(loom_scoped_records, mnesia:system_info(tables))),
    mnesia:dirty_write(loom_mnesia_counters, {loom_mnesia_counters, global, 999}),
    ?assertThrow({import_error, source_changed}, loom_store_import:commit(<<"imported">>, Snapshot, [{projects, Done}], Summary)),
    ?assertEqual([], loom_store:list({loom_store_mnesia, <<"imported">>}, projects)),
    ?assertEqual([], mnesia:dirty_read(loom_import_receipts, <<"imported">>))
end) end}.

unsupported_and_bounded_source_test_() -> {timeout, 30, fun() ->
    with_mnesia(fun() ->
        seed(), [{_, _, Attrs} | _] = legacy_tables(),
        {atomic, ok} = mnesia:transform_table(loom_engine_projects,
            fun(P) -> setelement(3, legacy(project, P), #{objective => <<"coding">>}) end, Attrs),
        ?assertEqual({error, unsupported_product_record}, loom_import:preview(<<"imported">>, scope()))
    end),
    with_mnesia(fun() ->
        seed(),
        {atomic, ok} = mnesia:transform_table(loom_engine_notifications, ignore, [id, future]),
        ?assertEqual({error, incompatible_source_table}, loom_import:preview(<<"imported">>, scope()))
    end),
    with_mnesia(fun() ->
        seed(),
        {atomic, ok} = mnesia:transaction(fun() ->
            lists:foreach(fun(N) -> mnesia:write(loom_engine_events,
                #event{id = 1000 + N, project_id = <<"unused">>}, write) end, lists:seq(1, 10001))
        end),
        ?assertEqual({error, import_too_large}, loom_import:preview(<<"imported">>, scope()))
    end)
end}.

legacy_layouts_test_() -> {timeout, 30, fun() -> with_mnesia(fun() ->
    {Done, _, _} = seed(),
    lists:foreach(fun({Table, Name, Attributes}) ->
        Physical = physical(Table),
        {atomic, ok} = mnesia:transform_table(Physical, fun(R) -> legacy(Name, R) end, Attributes)
    end, legacy_tables()),
    Source = loom_store_import:snapshot(),
    {ok, P} = loom_import:preview(<<"imported">>, scope()),
    {ok, _} = loom_import:apply(<<"imported">>, scope(), maps:get(digest, P)),
    {ok, Store} = loom_store:open(<<"imported">>),
    ?assertEqual({ok, Done}, loom_store:get(Store, projects, Done#project.id)),
    ?assertEqual(Source, loom_store_import:snapshot()),
    ?assertEqual(2, length(loom_store:list(Store, tasks)))
end) end}.

import_preflight_rejection_test_() -> {timeout, 30, fun() ->
    Cases = [
        {fun() -> mnesia:delete_table(loom_engine_events) end, incomplete_source},
        {fun() -> mnesia:dirty_write(loom_engine_projects, #project{id = <<"coding">>}) end, unsupported_product_record},
        {fun() -> mnesia:dirty_write(loom_engine_tasks, #task{id = <<"orphan">>, project_id = <<"missing">>}) end, invalid_source},
        {fun() -> mnesia:dirty_write(loom_engine_cost_ledger, #cost_ledger_entry{id = <<"unknown-cost">>}) end, unsupported_cost_ledger},
        {fun() -> mnesia:dirty_write(loom_mnesia_counters, {loom_mnesia_counters, global, -1}) end, invalid_source_counter},
        {fun() -> change_project(fun(W) -> W#{retry_schedule => #{status => scheduled}} end) end, pending_retry_schedule},
        {fun() -> change_project(fun(W) -> W#{instance_id => <<"other">>} end) end, identity_mismatch},
        {fun() -> change_project(fun(W) -> W#{definition => #{schema_version => 999}} end) end, invalid_definition},
        {fun() -> {atomic, ok} = mnesia:create_table(loom_engine_retired, [{disc_copies, [node()]}, {attributes, [id, value]}]),
            mnesia:dirty_write(loom_engine_retired, {loom_engine_retired, 1, private}) end, unsupported_source_table}
    ],
    lists:foreach(fun({Mutate, Error}) -> with_mnesia(fun() ->
        seed(), Mutate(),
        ?assertEqual({error, Error}, loom_import:preview(<<"imported">>, scope())),
        ?assertNot(lists:member(loom_scoped_records, mnesia:system_info(tables)))
    end) end, Cases)
end}.

target_and_digest_test_() -> {timeout, 30, fun() -> with_mnesia(fun() ->
    seed(), {ok, P} = loom_import:preview(<<"imported">>, scope()), D = maps:get(digest, P),
    ?assertEqual({error, identity_mismatch}, loom_import:preview(<<"renamed">>, scope())),
    ?assertEqual({error, identity_mismatch}, loom_import:preview(<<"imported">>, (scope())#{tenant => <<"other">>})),
    ?assertEqual({error, source_changed}, loom_import:apply(<<"imported">>, scope(), <<"wrong">>)),
    mnesia:dirty_write(loom_mnesia_counters, {loom_mnesia_counters, global, 901}),
    ?assertEqual({error, source_changed}, loom_import:apply(<<"imported">>, scope(), D)),
    {ok, New} = loom_import:preview(<<"imported">>, scope()),
    {ok, S} = loom_store:open(<<"imported">>),
    mnesia:dirty_write(loom_scoped_schemas, {loom_scoped_schema, <<"imported">>, 999}),
    ?assertEqual({error, unsupported_target_schema}, loom_import:preview(<<"imported">>, scope())),
    mnesia:dirty_write(loom_scoped_schemas, {loom_scoped_schema, <<"imported">>, 5}),
    loom_store:put(S, projects, #project{id = <<"existing">>}),
    ?assertEqual({error, target_not_empty}, loom_import:apply(<<"imported">>, scope(), maps:get(digest, New))),
    loom_store:delete(S, projects, <<"existing">>), loom_store:next_event_id(S),
    ?assertEqual({error, target_not_empty}, loom_import:preview(<<"imported">>, scope())),
    ?assertEqual([], filelib:wildcard(filename:join(mnesia:system_info(directory), "loom-before-standalone-import-*.backup"))),
    ?assertEqual({atomic, {error, nested_transaction}}, mnesia:transaction(fun() -> loom_import:preview(<<"imported">>, scope()) end))
end) end}.

atomic_rollback_test_() -> {timeout, 30, fun() -> with_mnesia(fun() ->
    {Done, _, _} = seed(),
    Snapshot = loom_store_import:snapshot(), {ok, Summary} = loom_import:preview(<<"imported">>, scope()),
    %% Exercise the import's own transaction failure after a valid staged write.
    ?assertThrow({import_error, import_transaction_failed}, loom_store_import:commit(<<"imported">>, Snapshot,
        [{projects, Done}, {tasks, invalid}], Summary)),
    {ok, Store} = loom_store:open(<<"imported">>),
    ?assertEqual([], loom_store:list(Store, projects)),
    ?assertEqual([{loom_scoped_counter, <<"imported">>, 0}], mnesia:dirty_read(loom_scoped_counters, <<"imported">>)),
    ?assertEqual([], mnesia:dirty_read(loom_import_receipts, <<"imported">>)),
    ?assertEqual(Snapshot, loom_store_import:snapshot()),
    {ok, _} = loom_import:apply(<<"imported">>, scope(), maps:get(digest, Summary))
end) end}.

concurrent_import_test_() -> {timeout, 30, fun() -> with_mnesia(fun() ->
    seed(), {ok, P} = loom_import:preview(<<"imported">>, scope()), D = maps:get(digest, P),
    %% Pre-create fixed infrastructure so this tests transactional import admission.
    {ok, _} = loom_store:open(<<"imported">>),
    Parent = self(),
    [spawn(fun() -> Parent ! {import_result, loom_import:apply(<<"imported">>, scope(), D)} end) || _ <- [1,2]],
    [A, B] = [receive {import_result, Result} -> Result after 15000 -> error(import_timeout) end || _ <- [1,2]],
    ?assertMatch({ok, _}, A), ?assertEqual(A, B),
    ?assertEqual(2, length(loom_store:list({loom_store_mnesia, <<"imported">>}, projects)))
end) end}.

counter_floor_test_() -> {timeout, 30, fun() -> with_mnesia(fun() ->
    seed(), mnesia:dirty_write(loom_mnesia_counters, {loom_mnesia_counters, global, 0}),
    {ok, P} = loom_import:preview(<<"imported">>, scope()),
    ?assertEqual(89, maps:get(counter_floor, P))
end) end}.

abrupt_import_test_() -> {timeout, 60, fun() ->
    Dir = filename:join("/tmp", "loom-import-vm-" ++ integer_to_list(erlang:system_time(nanosecond))),
    try lists:foreach(fun(Mode) ->
        Port = open_port({spawn_executable, os:find_executable("erl")}, [binary, exit_status, stderr_to_stdout,
            {args, ["+S", "2:2", "-noshell", "-pa", filename:dirname(code:which(loom_store)),
                filename:dirname(code:which(loom_import)), filename:dirname(code:which(?MODULE)),
                "-s", "loom_import_crash_fixture", "run", "-extra", Dir, Mode]}]),
        ?assertEqual({0, <<>>}, child_result(Port, <<>>))
    end, ["import", "reopen", "restore", "restore-imported"])
    after file:del_dir_r(Dir) end
end}.
child_result(Port, Acc) -> receive
    {Port, {data, B}} -> child_result(Port, <<Acc/binary, B/binary>>);
    {Port, {exit_status, S}} -> {S, Acc}
after 15000 -> port_close(Port), error({child_timeout, Acc}) end.

seed() ->
    ok = loom_store_mnesia:init(),
    {atomic, ok} = mnesia:create_table(loom_import_host_fixture,
        [{disc_copies, [node()]}, {attributes, [key, value]}]),
    mnesia:dirty_write(loom_import_host_fixture, {loom_import_host_fixture, evidence,
        #{receipt => <<"private-receipt">>, fence => retained}}),
    Command = submission(<<"completed">>),
    Done = seed_project(Command, completed, <<"execution-80">>),
    Active = seed_project(submission(<<"active">>), running, <<"execution-85">>),
    loom_store_mnesia:put(cost_ledger, #cost_ledger_entry{id = <<"cost-89">>,
        data = #{project_id => Done#project.id, amount => 1.5, at => 123}}),
    loom_store_mnesia:put(notifications, #notification{id = <<"notification-88">>, project_id = Done#project.id, status = delivered}),
    loom_store_mnesia:put(activity, #activity{id = <<"execution-80">>, data = #{entries => [], next_sequence => 1}}),
    mnesia:dirty_write(loom_mnesia_counters, {loom_mnesia_counters, global, 900}),
    {Done, Active, Command}.
seed_project(Command, Status, ExecutionId) ->
    P = loom_workflow:build((options())#{instance_id => <<"imported">>}, context(), Command),
    [T] = loom_workflow:tasks(P),
    Envelope0 = loom_workflow:envelope(P, T, ExecutionId),
    {ok, InputDigest} = loom_protocol:digest(payload, #{schema_version => 1, value => #{}}),
    Envelope = Envelope0#{input_digest => InputDigest, budget => #{reserved_microunits => 60}},
    Result = (maps:with([schema_version, instance_id, scope, workflow_id, task_id, attempt_id,
        operation_id, generation, input_digest], Envelope))#{outcome => completed, output => #{<<"answer">> => 7},
            receipt_ref => <<"private-receipt">>, usage_microunits => 25},
    Budget = #{reason => admitted, reserved_microunits => 60, limit_microunits => 1000, workflow_limit_microunits => 1000},
    ER = #{intent => Envelope, budget => Budget, capacity => #{reserved => true, limit => 2}},
    {Task, ExecutionResult} = case Status of
        completed -> {T#task{status = completed, execution_history = [#{operation_result => Result}]},
            ER#{result => Result, budget_usage => 25, budget_receipt => <<"private-receipt">>}};
        running -> {T#task{status = running}, ER}
    end,
    W = loom_workflow:metadata(P),
    Resume = resume_command(P#project.id), {ok, ResumeDigest} = loom_protocol:digest(resume, Resume),
    Commands = case Status of completed -> #{}; _ -> #{<<"original-resume">> => #{digest => ResumeDigest,
        reply => #{schema_version => 1, workflow_id => P#project.id, command_id => <<"original-resume">>, accepted => true}}} end,
    Next = P#project{status = case Status of completed -> completed; _ -> active end,
        planning_context = #{workflow => W#{revision => 2, commands => Commands, statuses => #{T#task.id => Status}}}},
    E = #execution{id = ExecutionId, project_id = P#project.id, task_id = T#task.id, status = Status, result = ExecutionResult},
    loom_store_mnesia:put(projects, Next), loom_store_mnesia:put(tasks, Task), loom_store_mnesia:put(executions, E),
    EventId = case Status of completed -> 70; _ -> 75 end,
    loom_store_mnesia:put(events, #event{id = EventId, project_id = P#project.id, type = workflow_updated, payload = #{workflow_revision => 2}, at = 123}),
    Next.

context() -> #{schema_version => 1, scope => scope(), actor => #{id => <<"host">>, authority_ref => <<"host-grant">>}}.
scope() -> #{application => <<"fixture">>, tenant => <<"tenant">>, resource => <<"resource">>}.
options() -> #{id => <<"imported">>, storage => mnesia, budget_microunits => 1000,
    capacity => #{max_outstanding => 2}, authorization => #{module => ?MODULE, options => #{}},
    operations => #{{<<"fixture">>, <<"1">>} => #{module => ?MODULE, options => #{}, effect => read_only, reserve_microunits => 60}}}.
execute(_, _) ->
    mnesia:dirty_write(loom_import_host_fixture, {loom_import_host_fixture, invoked, true}),
    error(import_must_not_invoke).
authorize(_, #{actor := #{id := <<"revoked">>}}, _, _) -> {error, denied};
authorize(_, _, _, _) -> allow.
submission(Id) -> #{schema_version => 1, command_id => Id, host_run_id => Id, input => #{},
    definition => #{schema_version => 1, name => <<"Import fixture">>, definition_version => <<"1">>, policy_version => <<"1">>,
        limits => #{max_steps => 4, max_attempts => 4, max_duration_ms => 3600000, max_output_bytes => 4096, max_cost_microunits => 1000},
        steps => [#{id => <<"work">>, kind => operation, operation => <<"fixture">>, operation_version => <<"1">>, dependencies => [], input => #{}}]}}.
query(Id) -> #{schema_version => 1, workflow_id => Id}.
resume_command(Id) -> #{schema_version => 1, workflow_id => Id, command_id => <<"original-resume">>, expected_revision => 1}.
change_project(Fun) ->
    [P | _] = loom_store_mnesia:list(projects),
    loom_store_mnesia:put(projects, P#project{planning_context = #{workflow => Fun(loom_workflow:metadata(P))}}).
physical(T) -> list_to_existing_atom("loom_engine_" ++ atom_to_list(T)).
tables() -> [projects, tasks, executions, events, notifications, activity, cost_ledger].
legacy_tables() -> [
    {projects, project, [id, objective_document, requested_by, autonomy_level, status, created_at, planning_context, acceptance]},
    {tasks, task, [id, project_id, title, description, acceptance_criteria, dependencies, priority, expected_files, worker_type, timeout,
        retry_policy, base_commit, branch, worktree, execution_history, validation_history, review_history, repair_history, repair_instructions,
        status, requested_by, autonomy_level]},
    {executions, execution, [id, project_id, task_id, attempt, status, adapter, model, runtime, location, queued_at, started_at, heartbeat_at,
        finished_at, duration_ms, exit_status, timed_out, cancellation, branch, worktree, base_commit, commit_sha, changed_files, log_ref,
        output, token_usage, cost, result]}].
legacy(project, P) -> {project, P#project.id, undefined, P#project.requested_by, supervised, P#project.status,
    P#project.created_at, P#project.planning_context, #{}};
legacy(task, T) -> {task, T#task.id, T#task.project_id, T#task.title, undefined, [], T#task.dependencies, T#task.priority, [], T#task.worker_type,
    undefined, T#task.retry_policy, undefined, undefined, undefined, T#task.execution_history, [], [], [], <<>>, T#task.status, T#task.requested_by, supervised};
legacy(execution, E) -> {execution, E#execution.id, E#execution.project_id, E#execution.task_id, E#execution.attempt, E#execution.status,
    undefined, undefined, local, #{}, E#execution.queued_at, E#execution.started_at, E#execution.heartbeat_at, E#execution.finished_at,
    E#execution.duration_ms, undefined, false, #{}, undefined, undefined, undefined, undefined, [], undefined, E#execution.output, #{}, undefined, E#execution.result}.

with_mnesia(Fun) ->
    _ = application:stop(mnesia), Previous = application:get_env(mnesia, dir),
    Dir = filename:join("/tmp", "loom-import-test-" ++ integer_to_list(erlang:system_time(nanosecond))),
    application:set_env(mnesia, dir, Dir),
    try Fun() after application:stop(mnesia),
        case Previous of {ok, V} -> application:set_env(mnesia, dir, V); undefined -> application:unset_env(mnesia, dir) end,
        file:del_dir_r(Dir)
    end.
