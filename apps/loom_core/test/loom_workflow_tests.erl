%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

-module(loom_workflow_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("loom_store/include/loom_store.hrl").
-export([execute/2, submit/2, inspect/2, cancel/3, authorize/4, redact/2, correction_vm/0, history_vm/0, bulk_vm/0, bulk_retry_vm/0]).

bulk_retry_mixed_test_() -> {timeout, 30, fun() -> each_history_store(100, fun(I, _) ->
    A = bulk_retry_run(I, <<"batch-retry-a">>), B = bulk_retry_run(I, <<"batch-retry-b">>),
    C = bulk_retry_command(<<"retry-batch">>, [A, B#{revision => 0}]),
    {ok, R} = loom_control:bulk_retry(I, context(), C),
    ?assertMatch(#{operation := retry, status := complete, counts := #{accepted := 1, rejected := 1}}, R),
    ?assertMatch([#{code := stale_revision}], [Row || Row = #{status := rejected} <- maps:get(results, R)]),
    Id = maps:get(workflow_id, A), After = await_status(I, Id, waiting_for_approval),
    ?assertEqual(2, maps:get(attempt_count, hd(maps:get(steps, After)))),
    ?assertEqual(maps:get(deadline_unix_ms, A), maps:get(deadline_unix_ms, After)),
    Events = all_events(I, Id, 0, []),
    ?assertEqual({ok, R}, loom_control:bulk_retry(I, context(), C#{targets => lists:reverse(maps:get(targets, C))})),
    ?assertEqual({ok, R}, bulk_result(I, <<"retry-batch">>)),
    ?assertEqual(Events, all_events(I, Id, 0, [])),
    [T | Rest] = maps:get(targets, C),
    Changed = [C#{reason => <<"changed">>}, C#{targets => Rest},
        C#{targets => [T#{attempt_id => <<"other-attempt">>} | Rest]},
        C#{targets => [T#{step_id => <<"other-step">>} | Rest]}, bulk_retry_command(<<"retry-batch">>, [A, B])],
    [?assertMatch({error, #{code := idempotency_conflict}}, loom_control:bulk_retry(I, context(), X)) || X <- Changed],
    ?assertMatch({error, #{code := idempotency_conflict}}, loom_control:bulk_cancel(I, context(), bulk_command(<<"retry-batch">>, [A]))),
    ?assertEqual(suspended, maps:get(status, snapshot(I, maps:get(workflow_id, B)))),
    ?assertEqual(1, length([E || E = #{type := <<"workflow_retry_requested">>} <- Events]))
end) end}.

bulk_retry_eligibility_test_() -> {timeout, 30, fun() -> each_history_store(100, fun(I, _) ->
    {Unverified, Inspect} = suspended_attempt(I, <<"bulk-unverified">>, #{}),
    UnverifiedTarget = maps:without([schema_version, command_id], Inspect),
    A = bulk_retry_run(I, <<"bulk-wrong-attempt">>),
    [Wrong] = maps:get(targets, bulk_retry_command(<<"unused">>, [A])),
    C = #{schema_version => 1, command_id => <<"unsafe-batch">>, reason => <<"Reviewed retry">>,
        targets => [UnverifiedTarget, Wrong#{attempt_id => <<"missing">>}]},
    ?assertMatch({ok, #{counts := #{rejected := 2, accepted := 0}}}, loom_control:bulk_retry(I, context(), C)),
    ?assertEqual(suspended, maps:get(status, snapshot(I, Unverified))),
    ?assertEqual(suspended, maps:get(status, snapshot(I, maps:get(workflow_id, A)))),
    %% Pending schedules remain authoritative; a batch cannot bypass their ownership.
    Schedule = (retry_command(A))#{not_before_unix_ms => maps:get(deadline_unix_ms, A) - 1000},
    {ok, _} = loom_control:schedule_retry(I, context(), Schedule),
    Current = snapshot(I, maps:get(workflow_id, A)),
    Target = Wrong#{expected_revision => maps:get(revision, Current)},
    ?assertMatch({ok, #{results := [#{status := rejected, code := retry_already_scheduled}]}},
        loom_control:bulk_retry(I, context(), C#{command_id => <<"scheduled-batch">>, targets => [Target]}))
end) end}.

bulk_retry_authority_test_() -> {timeout, 30, fun() -> each_history_store(100, fun(I, Policy) ->
    Runs = [bulk_retry_run(I, <<"bulk-retry-part-a">>), bulk_retry_run(I, <<"bulk-retry-part-b">>)],
    C = bulk_retry_command(<<"retry-partial">>, Runs),
    ets:insert(Policy, {bulk_retry, deny}),
    ?assertMatch({error, #{code := forbidden}}, loom_control:bulk_retry(I, context(), C)),
    ?assertMatch({error, #{code := not_found}}, bulk_result(I, <<"retry-partial">>)),
    ets:delete(Policy, bulk_retry), ets:insert(Policy, {retry, revoke_bulk}),
    ?assertMatch({ok, #{status := pending, counts := #{accepted := 1, pending := 1}}}, loom_control:bulk_retry(I, context(), C)),
    ?assertMatch({error, #{code := forbidden}}, loom_control:bulk_retry(I, context(), C)),
    ets:delete(Policy, retry), ets:delete(Policy, bulk_retry),
    ets:insert(Policy, {retry, deny}),
    ?assertMatch({ok, #{status := complete, counts := #{accepted := 1, rejected := 1}}}, loom_control:bulk_retry(I, context(), C)),
    ets:delete(Policy, retry),
    ?assertMatch({ok, #{counts := #{accepted := 1, rejected := 1}}}, loom_control:bulk_retry(I, context(), C)),
    Id = maps:get(workflow_id, hd(Runs)), ets:insert(Policy, {{deny_read, Id}, deny}),
    {ok, Masked} = bulk_result(I, <<"retry-partial">>),
    ?assertMatch([#{status := withheld}], [R || R = #{workflow_id := W} <- maps:get(results, Masked), W =:= Id]),
    Other = (context())#{actor => #{id => <<"other">>, authority_ref => <<"host-grant">>}},
    ?assertMatch({error, #{code := forbidden}}, loom_control:bulk_retry(I, Other, C)),
    ?assertMatch({error, #{code := not_found}}, loom_query:bulk_result(I, Other, #{schema_version => 1, command_id => <<"retry-partial">>}))
end) end}.

bulk_retry_concurrent_test_() -> {timeout, 30, fun() -> each_history_store(100, fun(I, _) ->
    A = bulk_retry_run(I, <<"bulk-retry-race">>), C = bulk_retry_command(<<"retry-race">>, [A]), Parent = self(),
    Workers = [spawn_monitor(fun() -> Parent ! {bulk_retry_race, loom_control:bulk_retry(I, context(), C)} end) || _ <- lists:seq(1, 8)],
    [receive {bulk_retry_race, Reply} -> ?assertMatch({ok, _}, Reply) after 5000 -> error(bulk_retry_race_timeout) end || _ <- Workers],
    [receive {'DOWN', Ref, process, Pid, normal} -> ok after 5000 -> error(bulk_retry_worker_failed) end || {Pid, Ref} <- Workers],
    ?assertMatch({ok, #{status := complete, counts := #{accepted := 1}}}, loom_control:bulk_retry(I, context(), C)),
    Id = maps:get(workflow_id, A), After = await_status(I, Id, waiting_for_approval),
    ?assertEqual(2, maps:get(attempt_count, hd(maps:get(steps, After)))),
    ?assertEqual(1, length([E || E = #{type := <<"workflow_retry_requested">>} <- all_events(I, Id, 0, [])]))
end) end}.

bulk_retry_versions_test_() -> {timeout, 30, fun() -> each_history_store(100, fun(I, _) ->
    A = bulk_run(I, <<"bulk-version-cancel">>), C = bulk_command(<<"legacy-cancel">>, [A]),
    {ok, R} = loom_control:bulk_cancel(I, context(), C),
    Store = loom_services:store(loom_instance:options(I)),
    [Legacy] = loom_store:list(Store, bulk_commands),
    ?assertMatch(#bulk_command{data = #{version := 1}}, Legacy),
    ?assertNot(maps:is_key(operation, Legacy#bulk_command.data)),
    ?assertEqual({ok, R}, loom_control:bulk_cancel(I, context(), C)),
    B = bulk_retry_run(I, <<"bulk-version-retry">>), RC = bulk_retry_command(<<"version-retry">>, [B]),
    ?assertMatch({error, #{code := idempotency_conflict}}, loom_control:bulk_retry(I, context(), RC#{command_id => <<"legacy-cancel">>})),
    {ok, RR} = loom_control:bulk_retry(I, context(), RC),
    [Record] = [X || X = #bulk_command{data = #{version := 2, operation := retry}} <- loom_store:list(Store, bulk_commands)],
    lists:foreach(fun(Data) ->
        ok = loom_store:put(Store, bulk_commands, Record#bulk_command{data = Data}),
        ?assertMatch({error, #{code := unsupported_bulk_version}}, bulk_result(I, <<"version-retry">>)),
        ?assertMatch({error, #{code := unsupported_bulk_version}}, loom_control:bulk_retry(I, context(), RC))
    end, [(Record#bulk_command.data)#{version => 99}, (Record#bulk_command.data)#{operation => cancel}]),
    ok = loom_store:put(Store, bulk_commands, Record),
    ?assertEqual({ok, RR}, loom_control:bulk_retry(I, context(), RC))
end) end}.

bulk_retry_interruption_test_() -> {timeout, 30, fun() -> each_history_store(100, fun(I, Policy) ->
    {C, Id} = bulk_retry_gap(I, Policy),
    Events = all_events(I, Id, 0, []),
    ?assertMatch({ok, #{status := pending}}, bulk_result(I, maps:get(command_id, C))),
    ?assertMatch({ok, #{counts := #{accepted := 1}}}, loom_control:bulk_retry(I, context(), C)),
    ?assertEqual(Events, all_events(I, Id, 0, []))
end) end}.

bulk_retry_gap(I, Policy) ->
    A = bulk_retry_run(I, <<"bulk-retry-gap">>), C = bulk_retry_command(<<"retry-gap">>, [A]),
    ets:insert(Policy, {retry, {pause, self()}}),
    {Caller, Ref} = spawn_monitor(fun() -> loom_control:bulk_retry(I, context(), C) end),
    receive {authorization_waiting, Recovery} ->
        exit(Caller, kill),
        receive {'DOWN', Ref, process, Caller, killed} -> ok after 5000 -> error(retry_caller_alive) end,
        ets:delete(Policy, retry), Recovery ! continue_authorization
    after 5000 -> error(retry_gap_timeout) end,
    Id = maps:get(workflow_id, A), _ = await_status(I, Id, waiting_for_approval), {C, Id}.

bulk_retry_restore_test_() -> {timeout, 45, fun() ->
    Dir = filename:join("/tmp", "loom-bulk-retry-vm-" ++ integer_to_list(erlang:system_time(nanosecond))),
    try lists:foreach(fun(Mode) ->
        Port = open_port({spawn_executable, os:find_executable("erl")}, [binary, exit_status, stderr_to_stdout,
            {args, ["+S", "2:2", "-noshell", "-pa"] ++ code:get_path() ++ ["-s", atom_to_list(?MODULE), "bulk_retry_vm", "-extra", Dir, Mode]}]),
        ?assertMatch({0, _}, loom_host_test_fixture:child_result(Port, <<>>))
    end, ["commit", "reopen", "restore"])
    after file:del_dir_r(Dir) end
end}.

bulk_retry_vm() ->
    [Dir, Mode] = init:get_plain_arguments(),
    ok = loom_pg_test_instance:vm_start(),
    ok = filelib:ensure_dir(filename:join(Dir, "manifest")),
    case Mode of "restore" -> ok = loom_pg_test_instance:restore(filename:join(Dir, "bulk.backup")); _ -> ok end,
    %% The scenario is a restart that suspends the run: explicit recovery, not
    %% the automatic default that reattaches it.
    with_instance(#{id => <<"bulk-retry-crash">>, storage => postgres_test, restart_recovery => explicit}, fun(I, Policy) ->
        case Mode of
            "commit" ->
                {C, Id} = bulk_retry_gap(I, Policy),
                ok = file:write_file(filename:join(Dir, "manifest"), term_to_binary({C, Id})),
                stop(I), ok = loom_pg_test_instance:backup(filename:join(Dir, "bulk.backup"));
            _ ->
                {ok, Bytes} = file:read_file(filename:join(Dir, "manifest")), {C, Id} = binary_to_term(Bytes),
                %% Suspended is visible during recovery init; the queued bootstrap
                %% still publishes its final workflow update. Drain it before the
                %% replay assertion so recovery events are not attributed to replay.
                ok = gen_server:call(loom_instance:service(I, loom_instance_recovery), ready),
                {ok, Sup} = loom_project_sup_sup:project_pid(loom_instance:service(I, loom_project_sup_sup), Id),
                {loom_project_coordinator, Coordinator, _, _} = lists:keyfind(loom_project_coordinator, 1,
                    supervisor:which_children(Sup)),
                _ = loom_project_coordinator:get_status(Coordinator),
                S = await_status(I, Id, suspended), 2 = maps:get(attempt_count, hd(maps:get(steps, S))),
                Events = all_events(I, Id, 0, []),
                {ok, #{status := pending, operation := retry}} = bulk_result(I, maps:get(command_id, C)),
                {ok, #{status := complete, counts := #{accepted := 1}}} = loom_control:bulk_retry(I, context(), C),
                Events = all_events(I, Id, 0, []),
                suspended = maps:get(status, snapshot(I, Id))
        end,
        erlang:halt(0, [{flush, false}])
    end).

bulk_retry_run(I, Name) ->
    {Id, C} = suspended_attempt(I, Name, #{<<"inspect_outcome">> => <<"safely_retryable">>,
        <<"retry_success">> => true, <<"resume_review">> => true}),
    {ok, _} = loom_control:reconcile(I, context(), C), _ = await_inspection(I, Id, C, checked), snapshot(I, Id).
bulk_retry_command(Id, Runs) ->
    #{schema_version => 1, command_id => Id, reason => <<"Reviewed safe retries">>,
        targets => [maps:without([schema_version, command_id], retry_command(R)) || R <- Runs]}.

bulk_cancellation_test_() -> {timeout, 30, fun() -> each_history_store(100, fun(I, _) ->
    A = bulk_run(I, <<"bulk-a">>), B = bulk_run(I, <<"bulk-b">>),
    Command = bulk_command(<<"batch">>, [A, B#{revision => maps:get(revision, B) + 1}]),
    {ok, Result} = loom_control:bulk_cancel(I, context(), Command),
    ?assertMatch(#{status := complete, counts := #{accepted := 1, rejected := 1}}, Result),
    [Rejected] = [R || R = #{status := rejected} <- maps:get(results, Result)],
    ?assertEqual(stale_revision, maps:get(code, Rejected)),
    Id = maps:get(workflow_id, A), _ = await_status(I, Id, cancelled),
    Events = all_events(I, Id, 0, []),
    ?assertEqual({ok, Result}, loom_control:bulk_cancel(I, context(), Command#{targets => lists:reverse(maps:get(targets, Command))})),
    ?assertEqual(Events, all_events(I, Id, 0, [])),
    ?assertEqual({ok, Result}, bulk_result(I, <<"batch">>)),
    [?assertMatch({error, #{code := idempotency_conflict}}, loom_control:bulk_cancel(I, context(), Changed)) || Changed <-
        [Command#{reason => <<"changed">>}, bulk_command(<<"batch">>, [A]), bulk_command(<<"batch">>, [A, B])]],
    ?assertMatch(#{status := waiting_for_approval}, snapshot(I, maps:get(workflow_id, B))),
    ?assertMatch({ok, #{counts := #{accepted := 1}}}, loom_control:bulk_cancel(I, context(), bulk_command(<<"new-batch">>, [B])))
end) end}.

bulk_authorization_test_() -> {timeout, 30, fun() -> each_history_store(100, fun(I, Policy) ->
    A = bulk_run(I, <<"bulk-auth">>), Command = bulk_command(<<"auth-batch">>, [A]),
    Store = loom_services:store(loom_instance:options(I)),
    ets:insert(Policy, {bulk_cancel, deny}),
    ?assertMatch({error, #{code := forbidden}}, loom_control:bulk_cancel(I, context(), Command)),
    ?assertEqual([], loom_store:list(Store, bulk_commands)), ets:delete(Policy, bulk_cancel),
    ets:insert(Policy, {cancel, deny}),
    ?assertMatch({ok, #{status := complete, results := [#{status := rejected, code := forbidden}]}},
        loom_control:bulk_cancel(I, context(), Command)),
    ets:delete(Policy, cancel),
    %% A definitive per-item refusal stays refused when the same batch is replayed.
    ?assertMatch({ok, #{results := [#{status := rejected}]}}, loom_control:bulk_cancel(I, context(), Command)),
    ?assertEqual(maps:get(revision, A), maps:get(revision, snapshot(I, maps:get(workflow_id, A)))),
    ets:insert(Policy, {{deny_read, maps:get(workflow_id, A)}, deny}),
    ?assertMatch({ok, #{results := [#{status := withheld, code := forbidden}]}}, bulk_result(I, <<"auth-batch">>)),
    ets:insert(Policy, {read_bulk, deny}),
    ?assertMatch({error, #{code := forbidden}}, bulk_result(I, <<"auth-batch">>)), ets:delete(Policy, read_bulk),
    OtherActor = (context())#{actor => #{id => <<"someone-else">>, authority_ref => <<"host-grant">>}},
    ?assertMatch({error, #{code := forbidden}}, loom_control:bulk_cancel(I, OtherActor, Command)),
    Q = #{schema_version => 1, command_id => <<"auth-batch">>},
    ?assertMatch({error, #{code := not_found}}, loom_query:bulk_result(I, OtherActor, Q)),
    OtherScope = (context())#{scope => (maps:get(scope, context()))#{resource => <<"other">>}},
    ?assertMatch({error, #{code := not_found}}, loom_query:bulk_result(I, OtherScope, Q)),
    ?assertMatch({ok, #{results := [#{status := withheld, code := not_found}]}}, loom_control:bulk_cancel(I, OtherScope, Command)),
    with_instance(fun(Other, _) -> ?assertMatch({error, #{code := not_found}}, loom_query:bulk_result(Other, context(), Q)) end)
end) end}.

bulk_concurrent_test_() -> {timeout, 30, fun() -> each_history_store(100, fun(I, _) ->
    A = bulk_run(I, <<"bulk-race">>), Command = bulk_command(<<"race-batch">>, [A]), Parent = self(),
    Workers = [spawn_monitor(fun() -> Parent ! {bulk_race, loom_control:bulk_cancel(I, context(), Command)} end) || _ <- lists:seq(1, 8)],
    [receive {bulk_race, Reply} -> ?assertMatch({ok, _}, Reply) after 5000 -> error(bulk_race_timeout) end || _ <- Workers],
    [receive {'DOWN', Ref, process, Pid, normal} -> ok after 5000 -> error(bulk_worker_failed) end || {Pid, Ref} <- Workers],
    ?assertMatch({ok, #{status := complete, counts := #{accepted := 1}}}, loom_control:bulk_cancel(I, context(), Command)),
    Id = maps:get(workflow_id, A), _ = await_status(I, Id, cancelled),
    Stops = [E || E = #{type := <<"workflow_stopping">>} <- all_events(I, Id, 0, [])],
    ?assertEqual(1, length(Stops))
end) end}.

bulk_pending_resume_test_() -> {timeout, 30, fun() -> each_history_store(100, fun(I, Policy) ->
    Runs = [bulk_run(I, <<"bulk-part-a">>), bulk_run(I, <<"bulk-part-b">>)],
    Command = bulk_command(<<"partial-batch">>, Runs),
    ets:insert(Policy, {cancel, revoke_bulk}),
    ?assertMatch({ok, #{status := pending, counts := #{accepted := 1, pending := 1}}},
        loom_control:bulk_cancel(I, context(), Command)),
    ?assertMatch({error, #{code := forbidden}}, loom_control:bulk_cancel(I, context(), Command)),
    ?assertMatch({ok, #{status := pending}}, bulk_result(I, <<"partial-batch">>)),
    ets:delete(Policy, cancel), ets:delete(Policy, bulk_cancel),
    ?assertMatch({ok, #{status := complete, counts := #{accepted := 2}}}, loom_control:bulk_cancel(I, context(), Command)),
    lists:foreach(fun(#{workflow_id := Id}) ->
        _ = await_status(I, Id, cancelled),
        ?assertEqual(1, length([E || E = #{type := <<"workflow_stopping">>} <- all_events(I, Id, 0, [])]))
    end, Runs)
end) end}.

bulk_interrupted_caller_test_() -> {timeout, 30, fun() -> each_history_store(100, fun(I, Policy) ->
    {Command, Id} = bulk_gap(I, Policy),
    Events = all_events(I, Id, 0, []),
    ?assertMatch({ok, #{status := pending, results := [#{status := pending}]}}, bulk_result(I, maps:get(command_id, Command))),
    ?assertMatch({ok, #{status := complete, counts := #{accepted := 1}}}, loom_control:bulk_cancel(I, context(), Command)),
    ?assertEqual(Events, all_events(I, Id, 0, []))
end) end}.

bulk_gap(I, Policy) ->
    A = bulk_run(I, <<"bulk-gap">>), Command = bulk_command(<<"gap-batch">>, [A]),
    ets:insert(Policy, {cancel, {pause, self()}}),
    {Caller, Ref} = spawn_monitor(fun() -> loom_control:bulk_cancel(I, context(), Command) end),
    receive {authorization_waiting, Coordinator} ->
        exit(Caller, kill),
        receive {'DOWN', Ref, process, Caller, killed} -> ok after 5000 -> error(caller_alive) end,
        ets:delete(Policy, cancel), Coordinator ! continue_authorization
    after 5000 -> error(bulk_gap_timeout) end,
    Id = maps:get(workflow_id, A), _ = await_status(I, Id, cancelled), {Command, Id}.

bulk_abrupt_restore_test_() -> {timeout, 45, fun() ->
    Dir = filename:join("/tmp", "loom-bulk-vm-" ++ integer_to_list(erlang:system_time(nanosecond))),
    try lists:foreach(fun(Mode) ->
        Port = open_port({spawn_executable, os:find_executable("erl")}, [binary, exit_status, stderr_to_stdout,
            {args, ["+S", "2:2", "-noshell", "-pa"] ++ code:get_path() ++ ["-s", atom_to_list(?MODULE), "bulk_vm", "-extra", Dir, Mode]}]),
        ?assertMatch({0, _}, loom_host_test_fixture:child_result(Port, <<>>))
    end, ["commit", "reopen", "restore"])
    after file:del_dir_r(Dir) end
end}.

bulk_vm() ->
    [Dir, Mode] = init:get_plain_arguments(),
    ok = loom_pg_test_instance:vm_start(),
    ok = filelib:ensure_dir(filename:join(Dir, "manifest")),
    case Mode of "restore" -> ok = loom_pg_test_instance:restore(filename:join(Dir, "bulk.backup")); _ -> ok end,
    with_instance(#{id => <<"bulk-crash">>, storage => postgres_test}, fun(I, Policy) ->
        case Mode of
            "commit" ->
                {Command, Id} = bulk_gap(I, Policy), Events = all_events(I, Id, 0, []),
                ok = file:write_file(filename:join(Dir, "manifest"), term_to_binary({Command, Id, Events})),
                stop(I), ok = loom_pg_test_instance:backup(filename:join(Dir, "bulk.backup"));
            _ ->
                {ok, Bytes} = file:read_file(filename:join(Dir, "manifest")), {Command, Id, Events} = binary_to_term(Bytes),
                {ok, #{status := pending}} = bulk_result(I, maps:get(command_id, Command)),
                {ok, #{status := complete, counts := #{accepted := 1}}} = loom_control:bulk_cancel(I, context(), Command),
                Events = all_events(I, Id, 0, []),
                {error, #{code := idempotency_conflict}} = loom_control:bulk_cancel(I, context(), Command#{reason => <<"changed">>})
        end,
        erlang:halt(0, [{flush, false}])
    end).

bulk_run(I, Name) ->
    {ok, #{workflow_id := Id}} = loom_control:submit(I, context(), submission(Name, #{})),
    await_status(I, Id, waiting_for_approval).
bulk_command(Id, Runs) -> #{schema_version => 1, command_id => Id, reason => <<"Operator cancellation">>,
    targets => [#{workflow_id => maps:get(workflow_id, R), expected_revision => maps:get(revision, R)} || R <- Runs]}.
bulk_result(I, Id) -> loom_query:bulk_result(I, context(), #{schema_version => 1, command_id => Id}).

idle_workflow_hibernation_test_() -> {timeout, 15, fun() -> with_instance(fun(I, _) ->
    {ok, #{workflow_id := Id}} = loom_control:submit(I, context(), submission(<<"idle-heaps">>, #{})),
    S = await_status(I, Id, waiting_for_approval),
    Manager = loom_instance:service(I, loom_project_sup_sup),
    {ok, Sup} = loom_project_sup_sup:project_pid(Manager, Id),
    Children = supervisor:which_children(Sup),
    {loom_project_coordinator, Coordinator, _, _} = lists:keyfind(loom_project_coordinator, 1, Children),
    {loom_scheduler, Scheduler, _, _} = lists:keyfind(loom_scheduler, 1, Children),
    {loom_task_sup, Tasks, _, _} = lists:keyfind(loom_task_sup, 1, Children),
    Pids = [Coordinator, Scheduler | [P || {_, P, _, _} <- supervisor:which_children(Tasks)]],
    Idle = fun() -> case lists:all(fun(P) ->
        case process_info(P, current_function) of
            {current_function, {erlang, hibernate, 3}} -> true;
            {current_function, {gen_server, loop_hibernate, 4}} -> true;
            {current_function, {gen_statem, loop_hibernate, 3}} -> true;
            _ -> false
        end
    end, Pids) of true -> {ok, ok}; false -> false end end,
    ok = await(Idle),
    %% Native reads preserve the hibernating processes. A gate decision wakes
    %% the coordinator/task and still commits exactly one receipt and outcome.
    ?assertEqual(maps:get(revision, S), maps:get(revision, snapshot(I, Id))),
    C = decision(S, lists:last(maps:get(steps, S)), approve),
    {ok, Receipt} = loom_control:decide_gate(I, context(), C),
    _ = await_status(I, Id, completed),
    ok = await(Idle),
    ?assertEqual({ok, Receipt}, loom_control:decide_gate(I, context(), C)),
    ?assert(lists:all(fun is_process_alive/1, Pids))
end) end}.

event_retention_test_() -> {timeout, 30, fun() -> each_history_store(3, fun(I, Policy) ->
    {ok, #{workflow_id := Id}} = loom_control:submit(I, context(), submission(<<"history">>, #{})),
    S = await_status(I, Id, waiting_for_approval), Revision = maps:get(revision, S),
    #{limit := 3, oldest_cursor := Floor, latest_cursor := Revision, truncated := true} = maps:get(event_history, S),
    ?assertEqual(Revision - 3, Floor),
    ?assertMatch({error, #{code := cursor_expired, oldest_cursor := Floor}}, event_page(I, Id, 0, 10)),
    {ok, #{events := [First], next_cursor := Next, has_more := true}} = event_page(I, Id, Floor, 1),
    ?assertEqual(Floor + 1, maps:get(sequence, First)),
    {ok, #{events := Rest, next_cursor := Revision, has_more := false}} = event_page(I, Id, Next, 10),
    ?assertEqual(lists:seq(Floor + 2, Revision), [maps:get(sequence, E) || E <- Rest]),
    ?assertMatch({ok, #{events := [], next_cursor := Revision}}, event_page(I, Id, Revision, 10)),
    ?assertMatch({error, #{code := cursor_ahead, latest_cursor := Revision}}, event_page(I, Id, Revision + 1, 10)),
    Other = (context())#{scope => (maps:get(scope, context()))#{resource => <<"other">>}},
    Q = #{schema_version => 1, workflow_id => Id, after_sequence => 0, limit => 10},
    ?assertEqual(loom_workflow:error_result(not_found), loom_query:events(I, Other, Q)),
    ets:insert(Policy, {read, deny}),
    ?assertEqual(loom_workflow:error_result(forbidden), event_page(I, Id, 0, 10)),
    ets:delete(Policy, read),
    Store = loom_services:store(loom_instance:options(I)),
    ?assertEqual(3, length(history_events(Store, Id))),
    {ok, #{workflow_id := Second}} = loom_control:submit(I, context(), submission(<<"other-history">>, #{})),
    _ = await_status(I, Second, waiting_for_approval),
    ?assertEqual(3, length(history_events(Store, Id))),
    ?assertEqual(3, length(history_events(Store, Second))),
    %% The event feed shows the retained events, each marked truncated.
    Feed = #{schema_version => 1, cursor => <<>>, limit => 100},
    {ok, #{entries := Entries, total := 6, expired_workflows := 2}} = loom_query:event_feed(I, context(), Feed),
    ?assertEqual(lists:sort([{W, maps:get(workflow_revision, E#event.payload)} || W <- [Id, Second], E <- history_events(Store, W)]),
        lists:sort([{W, N} || #{workflow_id := W, sequence := N} <- Entries])),
    ?assert(lists:all(fun(#{history_truncated := T}) -> T end, Entries))
end) end}.

filtered_events_test_() -> {timeout, 30, fun() -> each_history_store(100, fun(I, Policy) ->
    {ok, #{workflow_id := Id}} = loom_control:submit(I, context(), submission(<<"filtered-history">>, #{})),
    S = await_status(I, Id, waiting_for_approval), Gate = lists:last(maps:get(steps, S)),
    GateId = maps:get(gate_id, Gate),
    ?assertEqual(GateId, maps:get(gate_id, maps:get(gate, Gate))),
    {ok, _} = loom_control:decide_gate(I, context(), decision(S, Gate, approve)),
    Final = await_status(I, Id, completed),
    ?assertEqual(GateId, maps:get(gate_id, lists:last(maps:get(steps, Final)))),
    Q = #{schema_version => 1, workflow_id => Id, after_sequence => 0, limit => 1,
        types => [<<"workflow_submitted">>, <<"workflow_gate_decided">>]},
    {ok, #{events := [First], next_cursor := Cursor, has_more := true}} = loom_query:events(I, context(), Q),
    ?assertEqual(<<"workflow_submitted">>, maps:get(type, First)),
    {ok, #{events := [Last], next_cursor := End, has_more := false}} = loom_query:events(I, context(), Q#{after_sequence => Cursor}),
    ?assertEqual(<<"workflow_gate_decided">>, maps:get(type, Last)),
    ?assertEqual(GateId, maps:get(<<"gate_id">>, maps:get(data, Last))),
    ?assert(End > Cursor + 1),
    ?assertMatch({ok, #{events := [], has_more := false}}, loom_query:events(I, context(), Q#{after_sequence => End})),
    ?assertMatch({ok, #{events := []}}, loom_query:events(I, context(), Q#{types => [<<"unknown_future_event">>]})),
    ?assertEqual(Final, snapshot(I, Id)),
    ets:insert(Policy, {read, deny}),
    ?assertMatch({error, #{code := forbidden}}, loom_query:events(I, context(), Q)),
    ets:delete(Policy, read),
    Foreign = (context())#{scope => #{application => <<"other">>, tenant => <<"other">>, resource => <<"other">>}},
    ?assertMatch({error, #{code := not_found}}, loom_query:events(I, Foreign, Q))
end) end}.

event_receipt_retention_test_() -> {timeout, 30, fun() -> each_history_store(1, fun(I, _) ->
    Submit = submission(<<"retained-decision">>, #{}),
    {ok, Submitted = #{workflow_id := Id}} = loom_control:submit(I, context(), Submit),
    S = await_status(I, Id, waiting_for_approval), Gate = lists:last(maps:get(steps, S)),
    C = decision(S, Gate, approve), {ok, Receipt} = loom_control:decide_gate(I, context(), C),
    Final = await_status(I, Id, completed),
    ?assertEqual({ok, Receipt}, loom_control:decide_gate(I, context(), C)),
    ?assertEqual({ok, Submitted}, loom_control:submit(I, context(), Submit)),
    ?assertMatch({error, #{code := idempotency_conflict}}, loom_control:decide_gate(I, context(), C#{decision => reject})),
    Store = loom_services:store(loom_instance:options(I)),
    {ok, P} = loom_store:get(Store, projects, Id),
    #{audit := Audits} = maps:get(maps:get(command_id, C), maps:get(commands, loom_workflow:metadata(P))),
    [#{type := workflow_gate_decided, data := Audit}] = Audits,
    ?assertEqual(<<"host-receipt">>, maps:get(<<"receipt_ref">>, Audit)),
    ?assertEqual(maps:get(candidate_digest, C), maps:get(<<"candidate_digest">>, Audit)),
    ?assertEqual(<<"host-user">>, maps:get(<<"actor_id">>, Audit)),
    #{oldest_cursor := Floor} = maps:get(event_history, Final),
    {ok, #{events := [Event]}} = event_page(I, Id, Floor, 10),
    ?assertNotEqual(<<"workflow_gate_decided">>, maps:get(type, Event)),
    ?assertEqual(1, length(history_events(Store, Id)))
end) end}.

event_retention_rollback_test_() -> {timeout, 30, fun() -> each_history_store(1, fun(I, _) ->
    {ok, #{workflow_id := Id}} = loom_control:submit(I, context(), submission(<<"rollback-history">>, #{})),
    _ = await_status(I, Id, waiting_for_approval),
    Options = loom_instance:options(I), Store = loom_services:store(Options),
    {ok, Before} = loom_store:get(Store, projects, Id), Events = loom_store:list_events(Store, Id),
    _ = catch loom_store:transaction(Store, fun() ->
        loom_workflow:save(Before, maps:get(statuses, loom_workflow:metadata(Before)), Options, test_history, #{}),
        error(injected_after_prune)
    end),
    ?assertEqual({ok, Before}, loom_store:get(Store, projects, Id)),
    ?assertEqual(Events, loom_store:list_events(Store, Id))
end) end}.

event_retention_read_race_test_() -> {timeout, 30, fun() -> each_history_store(1, fun(I, Policy) ->
    {ok, #{workflow_id := Id}} = loom_control:submit(I, context(), submission(<<"history-race">>, #{})),
    S = await_status(I, Id, waiting_for_approval), Cursor = maps:get(revision, S),
    ets:insert(Policy, {read, {pause, self()}}), Parent = self(),
    spawn(fun() -> Parent ! {history_page, event_page(I, Id, Cursor, 10)} end),
    Reader = receive {authorization_waiting, Pid} -> Pid after 5000 -> error(no_reader) end,
    ets:delete(Policy, read),
    {ok, _} = loom_control:decide_gate(I, context(), decision(S, lists:last(maps:get(steps, S)), approve)),
    _ = await_status(I, Id, completed), Reader ! continue_authorization,
    receive {history_page, Result} -> ?assertMatch({error, #{code := cursor_expired}}, Result)
        after 5000 -> error(history_timeout) end
end) end}.

event_retention_options_test_() -> {timeout, 20, fun() ->
    [ ?assertEqual({error, invalid_instance_options}, loom_pg_test_instance:start_link(#{id => <<"bad-history">>, event_history_limit => N}))
        || N <- [0, -1, 1.5, 10001, infinity, undefined] ],
    with_instance(fun(I, _) ->
        {ok, #{workflow_id := Id}} = loom_control:submit(I, context(), submission(<<"unbounded-history">>, #{})),
        S = await_status(I, Id, waiting_for_approval),
        ?assertMatch(#{limit := null, oldest_cursor := 0, truncated := false}, maps:get(event_history, S)),
        {ok, #{events := Events}} = event_page(I, Id, 0, 500),
        ?assertEqual(maps:get(revision, S), length(Events))
    end)
end}.

event_retention_abrupt_restart_test_() -> {timeout, 45, fun() ->
    Dir = filename:join("/tmp", "loom-history-vm-" ++ integer_to_list(erlang:system_time(nanosecond))),
    try lists:foreach(fun(Mode) ->
        Port = open_port({spawn_executable, os:find_executable("erl")}, [binary, exit_status, stderr_to_stdout,
            {args, ["+S", "2:2", "-noshell", "-pa"] ++ code:get_path() ++ ["-s", atom_to_list(?MODULE), "history_vm", "-extra", Dir, Mode]}]),
        ?assertMatch({0, _}, loom_host_test_fixture:child_result(Port, <<>>))
    end, ["commit", "reopen", "restore"])
    after file:del_dir_r(Dir) end
end}.

history_vm() ->
    [Dir, Mode] = init:get_plain_arguments(),
    ok = loom_pg_test_instance:vm_start(),
    ok = filelib:ensure_dir(filename:join(Dir, "manifest")),
    case Mode of
        "restore" -> ok = loom_pg_test_instance:restore(filename:join(Dir, "history.backup"));
        _ -> ok
    end,
    Limit = case Mode of "commit" -> 1; _ -> 100 end,
    with_budget(#{id => <<"history-crash">>, storage => postgres_test, event_history_limit => Limit}, fun(I, Policy) ->
        Store = loom_services:store(loom_instance:options(I)),
        case Mode of
            "commit" ->
                {Id, C} = budget_attempt(I, <<"history-accounting">>, #{<<"remote_mode">> => <<"completed">>, <<"usage">> => 60}),
                Command = correction(I, Policy, C, <<"archived-correction">>, 60, 25),
                {ok, Receipt} = loom_control:correct_usage(I, context(), Command),
                Next = correction(I, Policy, C, <<"next-correction">>, 25, 30),
                {ok, _} = loom_control:correct_usage(I, context(), Next),
                {Held, HC} = budget_attempt(I, <<"history-held">>, #{}),
                S = snapshot(I, Id),
                ok = file:write_file(filename:join(Dir, "manifest"), term_to_binary({Id, C, Command, Receipt, Held, HC, maps:get(event_history, S)})),
                stop(I), ok = loom_pg_test_instance:backup(filename:join(Dir, "history.backup"));
            _ ->
                {ok, Bytes} = file:read_file(filename:join(Dir, "manifest")),
                {Id, C, Command, Receipt, Held, HC, History} = binary_to_term(Bytes),
                trust_correction(I, Policy, Command),
                {ok, Receipt} = loom_control:correct_usage(I, context(), Command),
                History = maps:get(event_history, snapshot(I, Id)),
                #{limit := 1, oldest_cursor := Floor} = History,
                {error, #{code := cursor_expired}} = event_page(I, Id, 0, 10),
                {ok, #{events := [_]}} = event_page(I, Id, Floor, 10),
                #{usage_microunits := 30, original_usage_microunits := 60, correction_count := 2} = maps:get(budget, evidence(I, Id, C)),
                #{status := reserved, usage_microunits := null} = maps:get(budget, evidence(I, Held, HC)),
                {ok, #{aggregate := #{execution := #{outstanding_reservations := #{held := 1}}}}} =
                    loom_query:list(I, context(), #{schema_version => 1, after_id => <<>>, limit => 1,
                        include_execution => true, search => <<"history-held">>}),
                {ok, P} = loom_store:get(Store, projects, Id),
                #{audit := [#{type := operation_usage_corrected}]} = maps:get(maps:get(command_id, Command), maps:get(commands, loom_workflow:metadata(P))),
                {Blocked, BC} = budget_attempt(I, <<"history-blocked">>, #{}),
                #{reason := instance_budget_exhausted} = maps:get(budget, evidence(I, Blocked, BC)),
                receive {submission_started, _, _, _} -> error(unexpected_dispatch) after 20 -> ok end
        end,
        erlang:halt(0, [{flush, false}])
    end).

each_history_store(Limit, Fun) ->
    with_instance(#{storage => ets, event_history_limit => Limit}, Fun),
    with_postgres(fun() -> with_instance(#{storage => postgres_test, event_history_limit => Limit}, Fun) end).
event_page(I, Id, After, Limit) -> loom_query:events(I, context(),
    #{schema_version => 1, workflow_id => Id, after_sequence => After, limit => Limit}).
history_events(Store, Id) -> [E || E = #event{payload = #{workflow_revision := _}} <- loom_store:list_events(Store, Id)].

usage_correction_test_() -> {timeout, 30, fun() -> each_budget_store(fun(I, Policy) ->
    {Id, C} = budget_attempt(I, <<"correct">>, #{<<"remote_mode">> => <<"completed">>, <<"usage">> => 60}),
    Store = loom_services:store(loom_instance:options(I)),
    {ok, Original} = loom_store:get(Store, executions, maps:get(attempt_id, C)),
    Before = snapshot(I, Id),
    Down = correction(I, Policy, C, <<"refund">>, 60, 25),
    {ok, R1} = loom_control:correct_usage(I, context(), Down),
    ?assertEqual({ok, R1}, loom_control:correct_usage(I, context(), Down)),
    ?assertMatch(#{usage_microunits := 25, original_usage_microunits := 60, correction_count := 1},
        maps:get(budget, evidence(I, Id, C))),
    ?assertEqual(completed, maps:get(status, snapshot(I, Id))),
    ?assertEqual(maps:get(output, hd(maps:get(steps, Before))), maps:get(output, hd(maps:get(steps, snapshot(I, Id))))),
    {Held, HC} = budget_attempt(I, <<"now-admitted">>, #{}),
    ?assertMatch(#{status := reserved}, maps:get(budget, evidence(I, Held, HC))),
    Up = correction(I, Policy, C, <<"undercharge">>, 25, 150),
    {ok, _} = loom_control:correct_usage(I, context(), Up),
    ?assertMatch(#{status := overrun, usage_microunits := 150, original_usage_microunits := 60, correction_count := 2},
        maps:get(budget, evidence(I, Id, C))),
    ?assertEqual({ok, R1}, loom_control:correct_usage(I, context(), Down)),
    {ok, After} = loom_store:get(Store, executions, Original#execution.id),
    ?assertEqual(Original, After#execution{result = maps:remove(budget_corrections, After#execution.result)}),
    Events = [E || E = #event{type = operation_usage_corrected} <- loom_store:list_events(Store, Id)],
    ?assertEqual(2, length(Events)),
    ?assertEqual(maps:get(revision, Before) + 2, maps:get(revision, snapshot(I, Id))),
    {Denied, DC} = budget_attempt(I, <<"overrun-blocks">>, #{}),
    ?assertMatch(#{reason := instance_budget_exhausted}, maps:get(budget, evidence(I, Denied, DC)))
end) end}.

usage_correction_waiting_gate_test_() -> {timeout, 20, fun() ->
    Entry = #{module => ?MODULE, options => #{test_pid => self()}, effect => read_only, reserve_microunits => 60},
    with_instance(#{budget_microunits => 1000, operations => #{{<<"fixture.draft">>, <<"1">>} => Entry#{dispatch => submit},
        {<<"fixture.review">>, <<"1">>} => Entry}}, fun(I, Policy) ->
        Submit = submission(<<"gate-accounting">>, #{<<"remote_mode">> => <<"completed">>, <<"usage">> => 60}),
        D = maps:get(definition, Submit),
        {ok, #{workflow_id := Id}} = loom_control:submit(I, context(), Submit#{definition => D#{limits => (maps:get(limits, D))#{max_cost_microunits => 1000}}}),
        S = await_status(I, Id, waiting_for_approval), _ = submitted_worker(Id),
        [Draft, Review, Gate] = maps:get(steps, S), [Attempt] = maps:get(attempts, Draft),
        C = #{schema_version => 1, workflow_id => Id, step_id => <<"draft">>, attempt_id => maps:get(attempt_id, Attempt)},
        Correct = correction(I, Policy, C, <<"gate-refund">>, 60, 25),
        {ok, _} = loom_control:correct_usage(I, context(), Correct),
        After = snapshot(I, Id),
        ?assertEqual(waiting_for_approval, maps:get(status, After)),
        [_, Review, Gate] = maps:get(steps, After),
        ?assertMatch({error, #{code := stale_revision}}, loom_control:decide_gate(I, context(), decision(S, Gate, approve))),
        ?assertMatch({ok, _}, loom_control:decide_gate(I, context(), decision(After, Gate, approve))),
        _ = await_status(I, Id, completed)
    end)
end}.

usage_correction_authority_test_() -> {timeout, 20, fun() -> with_budget(#{}, fun(I, Policy) ->
    {Id, C} = budget_attempt(I, <<"authority">>, #{<<"remote_mode">> => <<"completed">>, <<"usage">> => 60}),
    Down = correction(I, Policy, C, <<"verified-refund">>, 60, 25),
    ?assertMatch({error, #{code := forbidden}}, loom_control:correct_usage(I, context(), Down#{usage_microunits => 0})),
    ?assertMatch({error, #{code := forbidden}}, loom_control:correct_usage(I, context(), Down#{receipt_ref => <<"forged">>})),
    Other = (context())#{scope => (maps:get(scope, context()))#{tenant => <<"other">>}},
    ?assertMatch({error, #{code := not_found}}, loom_control:correct_usage(I, Other, Down)),
    ?assertMatch({error, #{code := usage_not_settled}}, loom_control:correct_usage(I, context(), Down#{step_id => <<"review">>})),
    ?assertMatch({error, #{code := usage_not_settled}}, loom_control:correct_usage(I, context(), Down#{attempt_id => <<"missing">>})),
    Stale = Down#{expected_usage_microunits => 59}, trust_correction(I, Policy, Stale),
    ?assertMatch({error, #{code := stale_usage}}, loom_control:correct_usage(I, context(), Stale)),
    trust_correction(I, Policy, Down),
    {ok, Receipt} = loom_control:correct_usage(I, context(), Down),
    Conflict = Down#{reason => <<"changed">>}, trust_correction(I, Policy, Conflict),
    ?assertMatch({error, #{code := idempotency_conflict}}, loom_control:correct_usage(I, context(), Conflict)),
    trust_correction(I, Policy, Down), ets:insert(Policy, {correct_usage, deny}),
    ?assertMatch({error, #{code := forbidden}}, loom_control:correct_usage(I, context(), Down)),
    ets:delete(Policy, correct_usage),
    ?assertEqual({ok, Receipt}, loom_control:correct_usage(I, context(), Down)),
    Reused = Down#{command_id => <<"reused">>, expected_revision => maps:get(revision, snapshot(I, Id)),
        expected_usage_microunits => 25, usage_microunits => 0}, trust_correction(I, Policy, Reused),
    ?assertMatch({error, #{code := usage_receipt_conflict}}, loom_control:correct_usage(I, context(), Reused)),
    ?assertMatch(#{correction_count := 1, usage_microunits := 25}, maps:get(budget, evidence(I, Id, C)))
end) end}.

usage_correction_unknown_and_schema_test_() -> {timeout, 20, fun() ->
    lists:foreach(fun(Input) -> with_budget(#{}, fun(I, _) ->
        {Id, C} = budget_attempt(I, <<"unknown-correction">>, Input),
        Command = C#{expected_usage_microunits => 0, usage_microunits => 0, reason => <<"refund">>, receipt_ref => <<"proof">>},
        ?assertMatch({error, #{code := usage_not_settled}}, loom_control:correct_usage(I, context(), Command)),
        ?assertMatch(#{status := reserved, usage_microunits := null}, maps:get(budget, evidence(I, Id, C))),
        [begin
            ?assertMatch({error, _}, loom_protocol:validate(correct_usage, Command#{usage_microunits => N})),
            ?assertMatch({error, _}, loom_protocol:validate(correct_usage, Command#{expected_usage_microunits => N}))
        end || N <- [-1, 0.5, 9007199254740992]],
        ?assertMatch({error, _}, loom_protocol:validate(correct_usage, Command#{reason => binary:copy(<<"x">>, 513)})),
        ?assertMatch({error, _}, loom_protocol:validate(correct_usage, Command#{extra => true}))
    end) end, [#{}, #{<<"remote_mode">> => <<"completed">>}])
end}.

usage_correction_race_test_() -> {timeout, 30, fun() -> each_budget_store(fun(I, Policy) ->
    {Id, C} = budget_attempt(I, <<"race-correction">>, #{<<"remote_mode">> => <<"completed">>, <<"usage">> => 60}),
    First = correction(I, Policy, C, <<"first">>, 60, 25),
    Second = correction(I, Policy, C, <<"second">>, 60, 0),
    ets:insert(Policy, {correct_usage, {pause, self()}}), Parent = self(),
    spawn(fun() -> Parent ! {correction_result, loom_control:correct_usage(I, context(), First)} end),
    Caller = receive {authorization_waiting, Pid} -> Pid after 5000 -> error(no_authorization) end,
    ets:delete(Policy, correct_usage), {ok, _} = loom_control:correct_usage(I, context(), Second),
    Caller ! continue_authorization,
    receive {correction_result, Result} -> ?assertMatch({error, #{code := stale_revision}}, Result)
        after 5000 -> error(correction_timeout) end,
    ?assertMatch(#{usage_microunits := 0, correction_count := 1}, maps:get(budget, evidence(I, Id, C)))
end) end}.

usage_correction_shared_receipt_test_() -> {timeout, 30, fun() -> each_budget_store(fun(I, Policy) ->
    {_, A} = budget_attempt(I, <<"receipt-race-a">>, #{<<"remote_mode">> => <<"completed">>, <<"usage">> => 0}),
    {_, B} = budget_attempt(I, <<"receipt-race-b">>, #{<<"remote_mode">> => <<"completed">>, <<"usage">> => 0}),
    First = correction(I, Policy, A, <<"receipt-first">>, 0, 1),
    Second = (correction(I, Policy, B, <<"receipt-second">>, 0, 1))#{receipt_ref => maps:get(receipt_ref, First)},
    %% Explicitly authorize both calls before either transaction. The engine
    %% must still reject reuse across different workflow revisions/attempts.
    ets:insert(Policy, {correct_usage, {pause, self()}}), Parent = self(),
    [spawn(fun() -> Parent ! {receipt_race, loom_control:correct_usage(I, context(), C)} end) || C <- [First, Second]],
    Callers = [receive {authorization_waiting, Pid} -> Pid after 5000 -> error(no_receipt_authorization) end || _ <- [1,2]],
    [Pid ! continue_authorization || Pid <- Callers],
    Results = [receive {receipt_race, R} -> R after 5000 -> error(receipt_race_timeout) end || _ <- [1,2]],
    ?assertEqual(1, length([ok || {ok, _} <- Results])),
    ?assertEqual(1, length([conflict || {error, #{code := usage_receipt_conflict}} <- Results])),
    Store = loom_services:store(loom_instance:options(I)),
    ?assertEqual(1, maps:get(global, loom_store:budget_totals(Store, maps:get(workflow_id, A))))
end) end}.

usage_correction_bound_test_() -> {timeout, 20, fun() -> with_budget(#{}, fun(I, Policy) ->
    {Id, C} = budget_attempt(I, <<"correction-bound">>, #{<<"remote_mode">> => <<"completed">>, <<"usage">> => 0}),
    lists:foreach(fun(N) ->
        Command = correction(I, Policy, C, integer_to_binary(N), N - 1, N),
        ?assertMatch({ok, _}, loom_control:correct_usage(I, context(), Command))
    end, lists:seq(1, 32)),
    Last = correction(I, Policy, C, <<"overflow">>, 32, 33),
    ?assertMatch({error, #{code := usage_correction_limit_reached}}, loom_control:correct_usage(I, context(), Last)),
    ?assertMatch(#{usage_microunits := 32, original_usage_microunits := 0, correction_count := 32}, maps:get(budget, evidence(I, Id, C)))
end) end}.

usage_correction_later_evidence_test_() -> {timeout, 20, fun() -> with_budget(#{}, fun(I, Policy) ->
    {Id, C} = budget_attempt(I, <<"later-evidence">>, #{<<"inspect_mode">> => <<"blocked">>,
        <<"inspect_outcome">> => <<"safely_retryable">>}),
    {ok, _} = loom_control:reconcile(I, context(), C),
    inspection_worker(Id) ! {finish_with_usage, 60}, _ = await_inspection(I, Id, C, checked),
    Command = correction(I, Policy, C, <<"known-refund">>, 60, 25),
    {ok, _} = loom_control:correct_usage(I, context(), Command),
    Next = C#{command_id => <<"later-check">>, expected_revision => maps:get(revision, snapshot(I, Id))},
    {ok, _} = loom_control:reconcile(I, context(), Next),
    inspection_worker(Id) ! {finish_with_usage, 99},
    After = await_inspection(I, Id, Next, checked),
    ?assertMatch(#{usage_microunits := 25, original_usage_microunits := 60, correction_count := 1}, maps:get(budget, After)),
    ?assertEqual(suspended, maps:get(status, snapshot(I, Id))),
    ?assertEqual(uncertain, maps:get(status, After))
end) end}.

usage_correction_abrupt_restart_test_() -> {timeout, 45, fun() ->
    Dir = filename:join("/tmp", "loom-accounting-vm-" ++ integer_to_list(erlang:system_time(nanosecond))),
    try lists:foreach(fun(Mode) ->
        Port = open_port({spawn_executable, os:find_executable("erl")}, [binary, exit_status, stderr_to_stdout,
            {args, ["+S", "2:2", "-noshell", "-pa"] ++ code:get_path() ++ ["-s", atom_to_list(?MODULE), "correction_vm", "-extra", Dir, Mode]}]),
        ?assertMatch({0, _}, loom_host_test_fixture:child_result(Port, <<>>))
    end, ["commit", "reopen", "reopen"])
    after file:del_dir_r(Dir) end
end}.

correction_vm() ->
    [Dir, Mode] = init:get_plain_arguments(),
    ok = loom_pg_test_instance:vm_start(),
    ok = filelib:ensure_dir(filename:join(Dir, "manifest")),
    with_budget(#{id => <<"accounting-crash">>, storage => postgres_test}, fun(I, Policy) ->
        Store = loom_services:store(loom_instance:options(I)),
        case Mode of
            "commit" ->
                {Id, C} = budget_attempt(I, <<"committed">>, #{<<"remote_mode">> => <<"completed">>, <<"usage">> => 60}),
                Command = correction(I, Policy, C, <<"durable-correction">>, 60, 25),
                {ok, Receipt} = loom_control:correct_usage(I, context(), Command),
                {Held, HC} = budget_attempt(I, <<"unknown-held">>, #{}),
                {ok, Execution} = loom_store:get(Store, executions, maps:get(attempt_id, C)),
                ok = file:write_file(filename:join(Dir, "manifest"), term_to_binary({Id, C, Command, Receipt, Held, HC, Execution}));
            "reopen" ->
                {ok, Bytes} = file:read_file(filename:join(Dir, "manifest")),
                {Id, C, Command, Receipt, Held, HC, Execution} = binary_to_term(Bytes),
                trust_correction(I, Policy, Command),
                {ok, Receipt} = loom_control:correct_usage(I, context(), Command),
                {ok, Execution} = loom_store:get(Store, executions, maps:get(attempt_id, C)),
                #{usage_microunits := 25, original_usage_microunits := 60, correction_count := 1} =
                    maps:get(budget, evidence(I, Id, C)),
                #{status := reserved, usage_microunits := null} = maps:get(budget, evidence(I, Held, HC)),
                {Blocked, BC} = budget_attempt(I, <<"still-blocked">>, #{}),
                #{reason := instance_budget_exhausted} = maps:get(budget, evidence(I, Blocked, BC)),
                [_] = [Event || Event = #event{type = operation_usage_corrected} <- loom_store:list_events(Store, Id)],
                receive {submission_started, _, _, _} -> error(unexpected_dispatch) after 20 -> ok end
        end,
        {ok, #{aggregate := #{usage := #{verified_usage_microunits := 25,
            reserved_microunits := 60, correction_count := 1, total_usage_microunits := null}}}} =
            loom_query:list(I, context(), #{schema_version => 1, after_id => <<>>, limit => 1, include_usage => true}),
        erlang:halt(0, [{flush, false}])
    end).

each_budget_store(Fun) ->
    with_budget(#{storage => ets}, Fun),
    with_postgres(fun() -> with_budget(#{storage => postgres_test}, Fun) end).
correction(I, Policy, C, Name, Previous, Usage) ->
    Command = C#{command_id => Name, expected_revision => maps:get(revision, snapshot(I, maps:get(workflow_id, C))),
        expected_usage_microunits => Previous, usage_microunits => Usage, receipt_ref => <<"correction-", Name/binary>>,
        reason => <<"Host verified accounting adjustment">>},
    trust_correction(I, Policy, Command), Command.
trust_correction(I, Policy, C) ->
    Store = loom_services:store(loom_instance:options(I)),
    {ok, #execution{result = R}} = loom_store:get(Store, executions, maps:get(attempt_id, C)),
    Resource = #{workflow_id => maps:get(workflow_id, C), command => C, envelope => maps:get(intent, R),
        original_usage_microunits => maps:get(budget_usage, R), original_receipt_ref => maps:get(budget_receipt, R)},
    ets:insert(Policy, {{correction_receipt, maps:get(receipt_ref, C)}, Resource}).

budget_race_test_() -> {timeout, 30, fun() ->
    lists:foreach(fun(Storage) ->
        Run = fun() -> with_budget(#{storage => Storage}, fun(I, _) ->
            Parent = self(),
            [spawn(fun() -> Parent ! {budget_admitted, loom_control:submit(I, context(), budget_submission(integer_to_binary(N), #{}))} end)
                || N <- lists:seq(1, 8)],
            Ids = [receive {budget_admitted, {ok, #{workflow_id := Id}}} -> Id after 5000 -> error(timeout) end || _ <- lists:seq(1, 8)],
            States = [await(fun() -> S = snapshot(I, Id), case maps:get(status, S) of
                V when V =:= suspended; V =:= failed -> {ok, S}; _ -> false end end) || Id <- Ids],
            ?assertEqual(1, length([S || S <- States, maps:get(status, S) =:= suspended])),
            ?assertEqual(7, length([S || S <- States, maps:get(status, S) =:= failed])),
            [Winner] = [S || S <- States, maps:get(status, S) =:= suspended],
            _ = submitted_worker(maps:get(workflow_id, Winner)),
            receive {submission_started, _, _, _} -> error(overspent) after 30 -> ok end
        end) end,
        case Storage of ets -> Run(); postgres_test -> with_postgres(Run) end
    end, [ets, postgres_test])
end}.

budget_usage_test_() -> {timeout, 30, fun() ->
    lists:foreach(fun(Used) -> with_budget(#{}, fun(I, _) ->
        {Id, C} = budget_attempt(I, <<"usage">>, #{<<"remote_mode">> => <<"completed">>, <<"usage">> => Used}),
        B = maps:get(budget, evidence(I, Id, C)),
        Expected = case Used > 60 of true -> overrun; false -> settled end,
        ?assertMatch(#{status := Expected, usage_microunits := Used, reserved_microunits := 60}, B),
        Command = budget_submission(<<"usage">>, #{<<"remote_mode">> => <<"completed">>, <<"usage">> => Used}),
        ?assertEqual({ok, #{schema_version => 1, workflow_id => Id}}, loom_control:submit(I, context(), Command)),
        {New, Next} = budget_attempt(I, <<"next">>, #{}),
        NextB = maps:get(budget, evidence(I, New, Next)),
        case Used + 60 =< 100 of
            true -> ?assertMatch(#{status := reserved}, NextB);
            false -> ?assertMatch(#{status := denied, reason := instance_budget_exhausted}, NextB)
        end
    end) end, [0, 25, 60, 150])
end}.

budget_late_usage_test_() -> {timeout, 20, fun() -> with_budget(#{}, fun(I, Policy) ->
    {Id, C} = budget_attempt(I, <<"late">>, #{<<"remote_mode">> => <<"completed">>, <<"inspect_usage">> => 25}),
    Before = evidence(I, Id, C),
    ?assertMatch(#{status := reserved, usage_microunits := null, usage_check_available := true}, maps:get(budget, Before)),
    ?assertMatch(#{status := released}, maps:get(capacity, Before)),
    ets:insert(Policy, {settle_usage, deny}),
    {ok, _} = loom_control:reconcile(I, context(), C),
    Denied = await_inspection(I, Id, C, checked),
    ?assertMatch(#{status := reserved}, maps:get(budget, Denied)),
    {DeniedId, DeniedC} = budget_attempt(I, <<"held-cost">>, #{}),
    ?assertMatch(#{status := denied}, maps:get(budget, evidence(I, DeniedId, DeniedC))),
    ets:delete(Policy, settle_usage),
    Next = C#{command_id => <<"check-usage">>, expected_revision => maps:get(revision, snapshot(I, Id))},
    {ok, Receipt} = loom_control:reconcile(I, context(), Next),
    After = await_inspection(I, Id, Next, checked),
    ?assertMatch(#{status := settled, usage_microunits := 25}, maps:get(budget, After)),
    ?assertEqual(maps:get(output, Before), maps:get(output, After)),
    ?assertEqual(completed, maps:get(status, snapshot(I, Id))),
    ?assertEqual({ok, Receipt}, loom_control:reconcile(I, context(), Next)),
    {Allowed, AllowedC} = budget_attempt(I, <<"released-cost">>, #{}),
    ?assertMatch(#{status := reserved}, maps:get(budget, evidence(I, Allowed, AllowedC)))
end) end}.

budget_unknown_and_bounds_test_() -> {timeout, 20, fun() ->
    lists:foreach(fun(Input) -> with_budget(#{}, fun(I, _) ->
        {Id, C} = budget_attempt(I, <<"unknown">>, Input),
        ?assertMatch(#{status := reserved, usage_microunits := null}, maps:get(budget, evidence(I, Id, C)))
    end) end, [#{<<"usage">> => 0}, #{<<"remote_mode">> => <<"completed">>},
        #{<<"remote_mode">> => <<"completed">>, <<"usage">> => -1},
        #{<<"remote_mode">> => <<"completed">>, <<"usage">> => 0.5}]),
    with_budget(#{}, fun(I, _) ->
        Command = budget_submission(<<"workflow-cap">>, #{}), D = maps:get(definition, Command),
        {ok, #{workflow_id := Id}} = loom_control:submit(I, context(), Command#{definition => D#{limits => (maps:get(limits, D))#{max_cost_microunits => 59}}}),
        S = await_status(I, Id, failed),
        ?assertMatch(#{status := denied, reason := workflow_budget_exhausted}, maps:get(budget, hd(maps:get(attempts, hd(maps:get(steps, S))))))
    end),
    lists:foreach(fun(N) -> ?assertEqual({error, invalid_instance_options}, loom_pg_test_instance:start_link(#{id => <<"bad-budget">>, budget_microunits => N})) end,
        [-1, 0.5, 9007199254740992])
end}.

budget_restart_test_() -> {timeout, 30, fun() -> with_postgres(fun() ->
    with_budget(#{storage => postgres_test}, fun(I, _) ->
        {Id, C} = budget_attempt(I, <<"restart-budget">>, #{<<"remote_mode">> => <<"completed">>, <<"inspect_usage">> => 25}),
        O = loom_instance:options(I), stop(I), loom_pg_test_instance:checkpoint(),
        Restart = (maps:with([operations, authorization, budget_microunits], O))#{id => maps:get(instance_id, O), storage => postgres_test},
        {ok, I2} = loom_pg_test_instance:start_link(Restart), unlink(I2),
        try
            {Blocked, BC} = budget_attempt(I2, <<"not-replenished">>, #{}),
            ?assertMatch(#{status := denied}, maps:get(budget, evidence(I2, Blocked, BC))),
            {ok, _} = loom_control:reconcile(I2, context(), C),
            ?assertMatch(#{status := settled, usage_microunits := 25}, maps:get(budget, await_inspection(I2, Id, C, checked))),
            {Allowed, AC} = budget_attempt(I2, <<"after-recovery">>, #{}),
            ?assertMatch(#{status := reserved}, maps:get(budget, evidence(I2, Allowed, AC)))
        after stop(I2) end
    end)
end) end}.

budget_admission_safety_test_() -> {timeout, 25, fun() ->
    Entry = #{module => ?MODULE, options => #{test_pid => self()}, effect => read_only},
    with_instance(#{budget_microunits => 100, operations => #{{<<"fixture.draft">>, <<"1">>} => Entry}}, fun(I, _) ->
        {ok, #{workflow_id := Id}} = loom_control:submit(I, context(), budget_submission(<<"no-reservation">>, #{})),
        S = await_status(I, Id, failed),
        ?assertMatch(#{reason := reservation_not_configured}, maps:get(budget, hd(maps:get(attempts, hd(maps:get(steps, S))))))
    end),
    with_postgres(fun() -> with_budget(#{storage => postgres_test}, fun(I, _) ->
        {Id, C} = budget_attempt(I, <<"legacy-spend">>, #{<<"remote_mode">> => <<"completed">>}),
        O = loom_instance:options(I), Store = loom_services:store(O),
        {ok, E} = loom_store:get(Store, executions, maps:get(attempt_id, C)),
        ok = loom_store:put(Store, executions, E#execution{result = maps:remove(budget, E#execution.result)}),
        {Blocked, BC} = budget_attempt(I, <<"unknown-history">>, #{}),
        ?assertMatch(#{reason := budget_history_unknown}, maps:get(budget, evidence(I, Blocked, BC))),
        ?assertEqual(completed, maps:get(status, snapshot(I, Id)))
    end) end)
end}.

budget_workflow_cumulative_test_() -> {timeout, 20, fun() ->
    Entry = #{module => ?MODULE, options => #{test_pid => self()}, effect => read_only, reserve_microunits => 60},
    with_instance(#{budget_microunits => 1000, operations => #{{<<"fixture.draft">>, <<"1">>} => Entry,
        {<<"fixture.review">>, <<"1">>} => Entry}}, fun(I, _) ->
        Command = submission(<<"cumulative-budget">>, #{}), D = maps:get(definition, Command),
        {ok, #{workflow_id := Id}} = loom_control:submit(I, context(), Command#{definition => D#{limits => (maps:get(limits, D))#{max_cost_microunits => 100}}}),
        S = await_status(I, Id, failed), [Draft, Review | _] = maps:get(steps, S),
        ?assertEqual(completed, maps:get(status, Draft)),
        ?assertMatch(#{status := reserved, usage_microunits := null}, maps:get(budget, hd(maps:get(attempts, Draft)))),
        ?assertMatch(#{reason := workflow_budget_exhausted}, maps:get(budget, hd(maps:get(attempts, Review))))
    end)
end}.

budget_interrupted_usage_test_() -> {timeout, 30, fun() -> with_postgres(fun() ->
    with_budget(#{storage => postgres_test}, fun(I, _) ->
        {Id, C} = budget_attempt(I, <<"usage-interrupted">>, #{<<"remote_mode">> => <<"completed">>,
            <<"inspect_mode">> => <<"blocked">>, <<"inspect_usage">> => 25}),
        {ok, Receipt} = loom_control:reconcile(I, context(), C),
        Pid = inspection_worker(Id), O = loom_instance:options(I), stop(I),
        ?assertNot(is_process_alive(Pid)), loom_pg_test_instance:checkpoint(),
        {ok, I2} = loom_pg_test_instance:start_link((maps:with([operations, authorization, budget_microunits], O))#{id => maps:get(instance_id, O), storage => postgres_test}), unlink(I2),
        try
            After = await_inspection(I2, Id, C, interrupted),
            ?assertEqual(completed, maps:get(status, After)),
            ?assertMatch(#{status := reserved, usage_microunits := null}, maps:get(budget, After)),
            ?assertEqual({ok, Receipt}, loom_control:reconcile(I2, context(), C)),
            Next = C#{command_id => <<"fresh-usage">>, expected_revision => maps:get(revision, snapshot(I2, Id))},
            {ok, _} = loom_control:reconcile(I2, context(), Next),
            Inspector = inspection_worker(Id), Inspector ! finish,
            ?assertMatch(#{status := settled, usage_microunits := 25}, maps:get(budget, await_inspection(I2, Id, Next, checked))),
            ?assertEqual(completed, maps:get(status, snapshot(I2, Id)))
        after stop(I2) end
    end)
end) end}.

with_budget(Overrides, Fun) ->
    Entry = #{module => ?MODULE, options => #{test_pid => self()}, effect => idempotent_mutation, dispatch => submit, reserve_microunits => 60},
    with_instance(maps:merge(#{budget_microunits => 100, operations => #{{<<"fixture.draft">>, <<"1">>} => Entry}}, Overrides), Fun).
budget_submission(Name, Input) ->
    D = definition(), [Step | _] = maps:get(steps, D),
    (submission(Name, Input))#{definition => D#{steps => [Step], limits => (maps:get(limits, D))#{max_cost_microunits => 1000}}}.
budget_attempt(I, Name, Input) ->
    {ok, #{workflow_id := Id}} = loom_control:submit(I, context(), budget_submission(Name, Input)),
    S = await(fun() -> Current = snapshot(I, Id), case maps:get(status, Current) of
        running -> false; _ -> {ok, Current} end end),
    [A] = maps:get(attempts, hd(maps:get(steps, S))),
    case maps:get(status, maps:get(budget, A)) of denied -> ok; _ -> _ = submitted_worker(Id) end,
    {Id, #{schema_version => 1, workflow_id => Id, step_id => <<"draft">>, attempt_id => maps:get(attempt_id, A),
        command_id => <<"budget-check">>, expected_revision => maps:get(revision, S)}}.

dispatch_acknowledgement_barrier_test() ->
    {ok, Store} = loom_store:open(<<"dispatch-barrier">>, ets),
    T = #task{id = <<"task">>, project_id = <<"project">>, status = ready},
    ok = loom_store:put(Store, tasks, T),
    E = #execution{id = <<"attempt">>, project_id = <<"project">>, task_id = T#task.id, status = running,
        result = #{intent => #{operation_id => <<"committed-before-dispatch">>}}},
    {ok, Task} = loom_task:resume_link(T, undefined, #{store => Store}),
    _ = loom_task:get_task(Task),
    Parent = self(),
    try
        loom_store:transaction(Store, fun() ->
            spawn(fun() -> Parent ! {dispatch_acknowledged, loom_task:with_execution(Task, start_running, E)} end),
            %% The writer cannot commit while this transaction owns the lock.
            %% A reply here would allow the scheduler to invoke external work early.
            receive {dispatch_acknowledged, _} -> error(dispatch_acknowledged_before_commit)
            after 100 -> ok end
        end),
        receive {dispatch_acknowledged, ok} -> ok after 5000 -> error(dispatch_ack_timeout) end,
        ?assertEqual({ok, E}, loom_store:get(Store, executions, E#execution.id))
    after gen_statem:stop(Task) end.

outstanding_admission_race_test_() -> {timeout, 40, fun() ->
    lists:foreach(fun(Storage) ->
        Run = fun() -> with_remote(#{storage => Storage, capacity => #{max_outstanding => 1}}, fun(I, _) ->
            Parent = self(),
            [spawn(fun() -> Parent ! {admitted, loom_control:submit(I, context(), submission(integer_to_binary(N),
                #{<<"remote">> => true}))} end) || N <- lists:seq(1, 8)],
            Ids = [receive {admitted, {ok, #{workflow_id := Id}}} -> Id after 5000 -> error(admission_timeout) end || _ <- lists:seq(1, 8)],
            Snapshots = [await(fun() -> S = snapshot(I, Id), case maps:get(status, S) of
                Status when Status =:= suspended; Status =:= failed -> {ok, S}; _ -> false end end) || Id <- Ids],
            ?assertEqual(1, length([S || S <- Snapshots, maps:get(status, S) =:= suspended])),
            ?assertEqual(7, length([S || S <- Snapshots, maps:get(status, S) =:= failed])),
            [Winner] = [S || S <- Snapshots, maps:get(status, S) =:= suspended],
            _ = submitted_worker(maps:get(workflow_id, Winner)),
            receive {submission_started, _, _, _} -> error(over_admitted) after 30 -> ok end,
            lists:foreach(fun(S) ->
                [A] = maps:get(attempts, hd(maps:get(steps, S))),
                Expected = case maps:get(status, S) of suspended -> held; failed -> denied end,
                ?assertMatch(#{status := Expected, limit_at_admission := 1}, maps:get(capacity, A))
            end, Snapshots)
        end) end,
        case Storage of ets -> Run(); postgres_test -> with_postgres(Run) end
    end, [ets, postgres_test])
end}.

outstanding_recovery_test_() -> {timeout, 30, fun() ->
    lists:foreach(fun(Outcome) -> with_remote(#{capacity => #{max_outstanding => 1}}, fun(I, Policy) ->
        {Id, C} = suspended_attempt(I, <<"held">>, #{<<"remote">> => true, <<"inspect_outcome">> => atom_to_binary(Outcome)}),
        _ = submitted_worker(Id),
        Denied = denied_outstanding(I, <<"before-check">>),
        ?assertMatch(#{status := denied, reason := outstanding_limit_reached}, maps:get(capacity, Denied)),
        %% Revoking evidence authority cannot free the reservation.
        ets:insert(Policy, {reconcile_complete, deny}),
        {ok, _} = loom_control:reconcile(I, context(), C),
        ?assertMatch(#{status := held}, maps:get(capacity, await_inspection(I, Id, C, failed))),
        _ = denied_outstanding(I, <<"forbidden-check">>),
        ets:delete(Policy, reconcile_complete),
        Next = C#{command_id => <<"verified-check">>, expected_revision => maps:get(revision, snapshot(I, Id))},
        {ok, Receipt} = loom_control:reconcile(I, context(), Next),
        E = await_inspection(I, Id, Next, checked),
        ?assertEqual({ok, Receipt}, loom_control:reconcile(I, context(), Next)),
        %% An attempt inspected as safe to repeat no longer holds its slot.
        case lists:member(Outcome, [completed, failed, cancelled, safely_retryable]) of
            true ->
                ?assertMatch(#{status := released}, maps:get(capacity, E)),
                {New, _} = suspended_attempt(I, <<"after-check">>, #{<<"remote">> => true}),
                _ = submitted_worker(New),
                _ = denied_outstanding(I, <<"no-double-release">>);
            false ->
                ?assertMatch(#{status := held}, maps:get(capacity, E)),
                _ = denied_outstanding(I, <<"still-held">>)
        end
    end) end, [completed, failed, cancelled, running, uncertain, safely_retryable])
end}.

outstanding_restart_test_() -> {timeout, 30, fun() -> with_postgres(fun() ->
    with_remote(#{storage => postgres_test}, fun(I, _) ->
        {Id, C} = suspended_attempt(I, <<"before-limit-enabled">>, #{<<"remote">> => true}),
        _ = submitted_worker(Id), O = loom_instance:options(I),
        %% Simulate a pre-reservation attempt: enabling a limit must count it.
        Store = loom_services:store(O), {ok, E} = loom_store:get(Store, executions, maps:get(attempt_id, C)),
        ok = loom_store:put(Store, executions, E#execution{result = maps:remove(capacity, E#execution.result)}),
        stop(I), loom_pg_test_instance:checkpoint(),
        Restart = (maps:with([operations, authorization], O))#{id => maps:get(instance_id, O), storage => postgres_test,
            capacity => #{max_outstanding => 1}},
        {ok, I2} = loom_pg_test_instance:start_link(Restart), unlink(I2),
        try
            %% Stored settings override boot changes. Enable the finite ceiling explicitly.
            {ok, _} = loom_control:set_outstanding_capacity(I2, context(), #{schema_version => 1,
                command_id => <<"enable-limit">>, expected_revision => 0, max_outstanding => 1,
                reason => <<"Count existing legacy reservations">>}),
            ?assertMatch(#{status := held}, maps:get(capacity, evidence(I2, Id, C))),
            _ = denied_outstanding(I2, <<"after-restart">>),
            %% Incomplete legacy intent evidence must not silently free a slot.
            Reopened = loom_services:store(loom_instance:options(I2)),
            {ok, Legacy} = loom_store:get(Reopened, executions, maps:get(attempt_id, C)),
            ok = loom_store:put(Reopened, executions, Legacy#execution{result = maps:remove(intent, Legacy#execution.result)}),
            ?assertMatch(#{status := held}, maps:get(capacity, evidence(I2, Id, C))),
            _ = denied_outstanding(I2, <<"legacy-missing-intent">>),
            ok = loom_store:put(Reopened, executions, Legacy),
            {ok, _} = loom_control:reconcile(I2, context(), C#{expected_revision => maps:get(revision, snapshot(I2, Id))}),
            ?assertMatch(#{status := released}, maps:get(capacity, await_inspection(I2, Id, C, checked))),
            {New, _} = suspended_attempt(I2, <<"capacity-restored">>, #{<<"remote">> => true}),
            _ = submitted_worker(New)
        after stop(I2) end
    end)
end) end}.

outstanding_queue_cancel_test_() -> {timeout, 20, fun() ->
    with_instance(#{capacity => #{max_workers => 1, max_outstanding => 2}}, fun(I, _) ->
        {ok, #{workflow_id := Active}} = loom_control:submit(I, context(), submission(<<"active-slot">>, #{<<"mode">> => <<"delayed">>})),
        _ = worker(Active),
        {ok, #{workflow_id := Queued}} = loom_control:submit(I, context(), submission(<<"queued-slot">>, #{})),
        S = await(fun() -> S0 = snapshot(I, Queued), case maps:get(attempts, hd(maps:get(steps, S0))) of
            [#{status := queued}] -> {ok, S0}; _ -> false end end),
        _ = denied_outstanding(I, <<"queue-full">>),
        {ok, _} = loom_control:cancel(I, context(), #{schema_version => 1, command_id => <<"cancel-queue">>,
            workflow_id => Queued, expected_revision => maps:get(revision, S), reason => <<"cancel queued work">>}),
        Cancelled = await_status(I, Queued, cancelled),
        [A] = maps:get(attempts, hd(maps:get(steps, Cancelled))),
        ?assertMatch(#{status := released, reason := not_dispatched}, maps:get(capacity, A)),
        {ok, #{workflow_id := New}} = loom_control:submit(I, context(), submission(<<"new-queue">>, #{})),
        _ = await(fun() -> S1 = snapshot(I, New), case maps:get(attempts, hd(maps:get(steps, S1))) of
            [#{capacity := #{status := held}}] -> {ok, S1}; _ -> false end end)
    end)
end}.

outstanding_queued_restart_test_() -> {timeout, 30, fun() -> with_postgres(fun() ->
    with_instance(#{storage => postgres_test, capacity => #{max_workers => 1, max_outstanding => 2}}, fun(I, _) ->
        {ok, #{workflow_id := Active}} = loom_control:submit(I, context(), submission(<<"crash-active">>, #{<<"mode">> => <<"delayed">>})),
        _ = worker(Active),
        {ok, #{workflow_id := Queued}} = loom_control:submit(I, context(), submission(<<"crash-queued">>, #{})),
        _ = await(fun() -> S = snapshot(I, Queued), case maps:get(attempts, hd(maps:get(steps, S))) of
            [#{status := queued}] -> {ok, S}; _ -> false end end),
        O = loom_instance:options(I), stop(I), loom_pg_test_instance:checkpoint(),
        %% Explicit recovery suspends both runs; automatic recovery would keep
        %% the queued attempt for its step (restart_recovery_test.exs).
        Restart = (maps:with([operations, authorization], O))#{id => maps:get(instance_id, O), storage => postgres_test,
            capacity => #{max_workers => 1, max_outstanding => 2}, restart_recovery => explicit},
        {ok, I2} = loom_pg_test_instance:start_link(Restart), unlink(I2),
        try
            ActiveS = await_status(I2, Active, suspended), QueuedS = await_status(I2, Queued, suspended),
            ?assertMatch(#{status := held}, maps:get(capacity, hd(maps:get(attempts, hd(maps:get(steps, ActiveS)))))),
            ?assertMatch(#{status := released, reason := not_dispatched}, maps:get(capacity, hd(maps:get(attempts, hd(maps:get(steps, QueuedS)))))),
            {ok, #{workflow_id := New}} = loom_control:submit(I2, context(), submission(<<"after-queued-crash">>, #{<<"mode">> => <<"delayed">>})),
            _ = worker(New), _ = denied_outstanding(I2, <<"post-crash-full">>)
        after stop(I2) end
    end)
end) end}.

outstanding_configuration_test() ->
    lists:foreach(fun(Limit) ->
        ?assertEqual({error, invalid_instance_options}, loom_pg_test_instance:start_link(#{id => <<"invalid">>, capacity => #{max_outstanding => Limit}}))
    end, [-1, 1.5, 1000001, <<"1">>]),
    with_instance(#{capacity => #{max_outstanding => 0}}, fun(I, _) ->
        _ = denied_outstanding(I, <<"closed">>),
        with_instance(#{capacity => #{max_outstanding => 1}}, fun(Other, _) ->
            {ok, #{workflow_id := Id}} = loom_control:submit(Other, context(), submission(<<"independent">>, #{})),
            _ = await_status(Other, Id, waiting_for_approval)
        end)
    end).

denied_outstanding(I, Name) ->
    {ok, #{workflow_id := Id}} = loom_control:submit(I, context(), submission(Name, #{})),
    S = await_status(I, Id, failed), [A] = maps:get(attempts, hd(maps:get(steps, S))),
    {ok, Evidence} = loom_query:attempt(I, context(), #{schema_version => 1, workflow_id => Id,
        step_id => <<"draft">>, attempt_id => maps:get(attempt_id, A)}),
    ?assertEqual(false, maps:get(input_available, Evidence)),
    Evidence.

remote_submission_test_() -> {timeout, 30, fun() -> with_remote(#{}, fun(I, _) ->
    {Id, C} = suspended_attempt(I, <<"remote">>, #{<<"remote">> => true}),
    _ = submitted_worker(Id),
    E = evidence(I, Id, C),
    ?assertMatch(#{status := acknowledged, outcome := running, handle_available := true}, maps:get(submission, E)),
    ?assertEqual(nomatch, binary:match(term_to_binary(E), <<"private-remote-id">>)),
    ?assertEqual(nomatch, binary:match(term_to_binary(snapshot(I, Id)), <<"private-remote-id">>)),
    ?assertEqual(uncertain, maps:get(status, E)),
    {ok, #{workflow_id := Id}} = loom_control:submit(I, context(), submission(<<"remote">>, #{<<"remote">> => true, <<"mode">> => <<"uncertain">>})),
    receive {submission_started, Id, _, _} -> error(replayed_submission) after 30 -> ok end,
    {ok, _} = loom_control:reconcile(I, context(), C),
    receive {remote_inspection, Id, #{loom_remote_ref := <<"private-remote-id">>}} -> ok after 5000 -> error(missing_remote_ref) end,
    Final = await_inspection(I, Id, C, checked),
    ?assertEqual(completed, maps:get(status, Final)),
    ?assertEqual(suspended, maps:get(status, snapshot(I, Id))),
    ?assertEqual(1, maps:get(attempt_count, hd(maps:get(steps, snapshot(I, Id)))))
end) end}.

remote_lost_response_test_() -> {timeout, 20, fun() -> with_remote(#{}, fun(I, _) ->
    {Id, C} = suspended_attempt(I, <<"lost-remote">>, #{<<"remote">> => true, <<"remote_mode">> => <<"lost">>}),
    _ = submitted_worker(Id),
    ?assertMatch(#{status := unconfirmed, handle_available := false}, maps:get(submission, evidence(I, Id, C))),
    {ok, _} = loom_control:reconcile(I, context(), C),
    receive {remote_inspection, Id, Options} -> ?assertNot(maps:is_key(loom_remote_ref, Options)) after 5000 -> error(inspect_timeout) end,
    Final = await_inspection(I, Id, C, checked),
    ?assertMatch(#{status := recovered, handle_available := true}, maps:get(submission, Final)),
    ?assertEqual(completed, maps:get(status, Final))
end) end}.

remote_validation_test_() -> {timeout, 30, fun() -> with_remote(#{}, fun(I, Policy) ->
    lists:foreach(fun(Mode) ->
        {Id, C} = suspended_attempt(I, Mode, #{<<"remote">> => true, <<"remote_mode">> => Mode}),
        _ = submitted_worker(Id),
        ?assertMatch(#{status := unconfirmed, handle_available := false}, maps:get(submission, evidence(I, Id, C)))
    end, [<<"missing_ref">>, <<"missing_receipt">>, <<"wrong_generation">>, <<"forged_receipt">>, <<"exception">>, <<"oversized_ref">>]),
    ets:insert(Policy, {submit_operation, deny}),
    {Id, _} = suspended_attempt(I, <<"no-submit-permission">>, #{<<"remote">> => true}),
    receive {submission_started, Id, _, _} -> error(unauthorized_submission) after 50 -> ok end,
    ets:delete(Policy, submit_operation),
    {ok, #{workflow_id := Revoked}} = loom_control:submit(I, context(), submission(<<"revoke-submit">>,
        #{<<"remote">> => true, <<"remote_mode">> => <<"blocked">>})),
    Pid = submitted_worker(Revoked), ets:insert(Policy, {submit_complete, deny}), Pid ! finish,
    S = await_status(I, Revoked, suspended), [Attempt] = maps:get(attempts, hd(maps:get(steps, S))),
    ?assertMatch(#{status := unconfirmed, handle_available := false}, maps:get(submission, Attempt))
end) end}.

remote_handle_fence_test_() -> {timeout, 20, fun() -> with_remote(#{}, fun(I, _) ->
    {Id, C} = suspended_attempt(I, <<"bad-handle">>, #{<<"remote">> => true, <<"inspect_mode">> => <<"wrong_remote_ref">>}),
    _ = submitted_worker(Id), {ok, _} = loom_control:reconcile(I, context(), C),
    E = await_inspection(I, Id, C, failed),
    ?assertEqual(invalid_inspection, maps:get(error, maps:get(reconciliation, E))),
    ?assertEqual(uncertain, maps:get(status, E)),
    {CancelId, CancelC} = suspended_attempt(I, <<"remote-cancel">>, #{<<"remote">> => true, <<"inspect_outcome">> => <<"cancelled">>}),
    _ = submitted_worker(CancelId), {ok, _} = loom_control:cancel_effect(I, context(), CancelC),
    receive {remote_inspection, CancelId, #{loom_remote_ref := <<"private-remote-id">>}} -> ok after 5000 -> error(missing_cancel_handle) end,
    Cancelled = await_inspection(I, CancelId, CancelC, checked),
    ?assertEqual(cancelled, maps:get(status, Cancelled)),
    %% Switching dispatch semantics under the pinned operation is incompatible.
    Store = loom_services:store(loom_instance:options(I)),
    {ok, Original} = loom_store:get(Store, executions, maps:get(attempt_id, C)),
    Adapter = maps:get(adapter, Original#execution.result),
    loom_store:put(Store, executions, Original#execution{result = (Original#execution.result)#{adapter => Adapter#{dispatch => execute}}}),
    ?assertMatch({error, #{code := incompatible_adapter}}, loom_control:reconcile(I, context(),
        C#{command_id => <<"changed-dispatch">>, expected_revision => maps:get(revision, snapshot(I, Id))}))
end) end}.

remote_timeout_test_() -> {timeout, 15, fun() -> with_remote(#{}, fun(I, _) ->
    {ok, #{workflow_id := Id}} = loom_control:submit(I, context(), submission(<<"remote-timeout">>,
        #{<<"remote">> => true, <<"remote_mode">> => <<"blocked">>})),
    Pid = submitted_worker(Id), timer:sleep(5050),
    S = await_status(I, Id, suspended),
    ?assertNot(is_process_alive(Pid)),
    [Attempt] = maps:get(attempts, hd(maps:get(steps, S))),
    ?assertMatch(#{status := unconfirmed, handle_available := false}, maps:get(submission, Attempt)),
    {ok, Evidence} = loom_query:attempt(I, context(), #{schema_version => 1, workflow_id => Id,
        step_id => <<"draft">>, attempt_id => maps:get(attempt_id, Attempt)}),
    ?assertEqual(#{<<"reason">> => <<"submission_timeout">>}, maps:get(output, Evidence))
end) end}.

remote_read_only_cancellation_test_() -> {timeout, 15, fun() ->
    Entry = #{module => ?MODULE, options => #{test_pid => self()}, effect => read_only, dispatch => submit},
    with_instance(#{capacity => #{max_outstanding => 1}, operations => #{{<<"fixture.draft">>, <<"1">>} => Entry, {<<"fixture.review">>, <<"1">>} => Entry}}, fun(I, _) ->
        {ok, #{workflow_id := Id}} = loom_control:submit(I, context(), submission(<<"remote-read-only">>,
            #{<<"remote">> => true, <<"remote_mode">> => <<"blocked">>})),
        Pid = submitted_worker(Id), S = snapshot(I, Id),
        {ok, _} = loom_control:cancel(I, context(), #{schema_version => 1, command_id => <<"stop-local">>,
            workflow_id => Id, expected_revision => maps:get(revision, S), reason => <<"stop local submission">>}),
        After = await_status(I, Id, suspended),
        ?assertNot(is_process_alive(Pid)),
        ?assertEqual(uncertain, maps:get(status, hd(maps:get(steps, After)))),
        _ = denied_outstanding(I, <<"remote-cancel-still-held">>)
    end)
end}.

remote_restart_test_() -> {timeout, 30, fun() -> with_postgres(fun() ->
    with_remote(#{storage => postgres_test}, fun(I, _) ->
        {Id, C} = suspended_attempt(I, <<"persisted-remote">>, #{<<"remote">> => true}),
        _ = submitted_worker(Id), Options = loom_instance:options(I),
        {ok, #{workflow_id := Blocked}} = loom_control:submit(I, context(), submission(<<"in-flight-remote">>,
            #{<<"remote">> => true, <<"remote_mode">> => <<"blocked">>})),
        Pid = submitted_worker(Blocked), stop(I), ?assertNot(is_process_alive(Pid)),
        Restart = (maps:with([operations, authorization], Options))#{id => maps:get(instance_id, Options), storage => postgres_test},
        {ok, I2} = loom_pg_test_instance:start_link(Restart), unlink(I2),
        try
            ?assertMatch(#{status := acknowledged, handle_available := true}, maps:get(submission, evidence(I2, Id, C))),
            _ = await_status(I2, Blocked, suspended),
            receive {submission_started, _, _, _} -> error(resubmitted_after_restart) after 50 -> ok end,
            Command = C#{expected_revision => maps:get(revision, snapshot(I2, Id))},
            {ok, _} = loom_control:reconcile(I2, context(), Command),
            receive {remote_inspection, Id, #{loom_remote_ref := <<"private-remote-id">>}} -> ok after 5000 -> error(lost_handle) end,
            ?assertEqual(completed, maps:get(status, await_inspection(I2, Id, C, checked)))
        after stop(I2) end
    end)
end) end}.

with_remote(Overrides, Fun) ->
    Entry = #{module => ?MODULE, options => #{test_pid => self()}, effect => idempotent_mutation, dispatch => submit},
    with_instance(Overrides#{operations => #{{<<"fixture.draft">>, <<"1">>} => Entry,
        {<<"fixture.review">>, <<"1">>} => maps:remove(dispatch, Entry)}}, Fun).
evidence(I, Id, C) -> {ok, E} = loom_query:attempt(I, context(), #{schema_version => 1, workflow_id => Id,
    step_id => maps:get(step_id, C), attempt_id => maps:get(attempt_id, C)}), E.
submitted_worker(Id) -> receive {submission_started, Id, Pid, _} -> Pid after 5000 -> error(submission_timeout) end.

submit(Envelope, #{test_pid := Parent}) ->
    Parent ! {submission_started, maps:get(workflow_id, Envelope), self(), Envelope},
    Mode = maps:get(<<"remote_mode">>, maps:get(<<"workflow">>, maps:get(input, Envelope)), <<>>),
    case Mode of <<"blocked">> -> receive finish -> ok end; <<"exception">> -> error(private_exception); _ -> ok end,
    Base = (maps:with([schema_version, instance_id, scope, workflow_id, task_id, attempt_id,
        operation_id, generation, input_digest], Envelope))#{outcome => running, output => 0,
            remote_ref => <<"private-remote-id">>, receipt_ref => <<"verified-submission">>},
    R = fixture_usage(Envelope, Base, <<"usage">>),
    case Mode of
        <<"completed">> -> R#{outcome => completed};
        <<"lost">> -> maps:without([remote_ref, receipt_ref], R#{outcome => uncertain});
        <<"missing_ref">> -> maps:remove(remote_ref, R);
        <<"missing_receipt">> -> maps:remove(receipt_ref, R);
        <<"wrong_generation">> -> R#{generation => 999};
        <<"forged_receipt">> -> R#{receipt_ref => <<"forged">>};
        <<"oversized_ref">> -> R#{remote_ref => binary:copy(<<"x">>, 257)};
        _ -> R
    end.

effect_cancellation_test_() -> {timeout, 30, fun() ->
    Check = fun(I, _) ->
        lists:foreach(fun(Outcome) ->
            {Id, C} = suspended_attempt(I, atom_to_binary(Outcome), #{<<"inspect_outcome">> => atom_to_binary(Outcome)}),
            {ok, Receipt} = loom_control:cancel_effect(I, context(), C),
            receive {cancellation_started, Id, #{command_id := CommandId}} ->
                ?assertEqual(maps:get(command_id, C), CommandId)
            after 5000 -> error(cancellation_not_dispatched) end,
            E = await_inspection(I, Id, C, checked), Check = maps:get(reconciliation, E),
            ?assertEqual(Outcome, maps:get(status, E)),
            ?assertEqual(cancel_effect, maps:get(action, Check)),
            ?assert(is_integer(maps:get(cancellation_requested_at_unix_ms, Check))),
            ?assertEqual({ok, Receipt}, loom_control:cancel_effect(I, context(), C)),
            ?assertMatch({error, #{code := idempotency_conflict}}, loom_control:reconcile(I, context(), C)),
            ?assertEqual(suspended, maps:get(status, snapshot(I, Id))),
            Events = all_events(I, Id, 0, []),
            [Requested] = [Event || Event <- Events, maps:get(type, Event) =:= <<"operation_cancellation_requested">>],
            ?assertEqual(<<"host-user">>, maps:get(<<"actor_id">>, maps:get(data, Requested))),
            receive {cancellation_started, Id, _} -> error(replayed_cancellation) after 20 -> ok end
        end, [cancelled, completed, failed])
    end,
    with_instance(Check), with_postgres(fun() -> with_instance(#{storage => postgres_test}, Check) end)
end}.

cancellation_validation_test_() -> {timeout, 30, fun() -> with_instance(fun(I, Policy) ->
    lists:foreach(fun(Mode) ->
        {Id, C} = suspended_attempt(I, Mode, #{<<"inspect_mode">> => Mode, <<"inspect_outcome">> => <<"cancelled">>}),
        {ok, _} = loom_control:cancel_effect(I, context(), C),
        E = await_inspection(I, Id, C, failed),
        ?assertEqual(uncertain, maps:get(status, E)),
        ?assert(is_integer(maps:get(cancellation_requested_at_unix_ms, maps:get(reconciliation, E)))),
        ?assertMatch({error, #{code := effect_cancellation_requested}}, loom_control:cancel_effect(I, context(),
            C#{command_id => <<"do-not-repeat">>, expected_revision => maps:get(revision, snapshot(I, Id))}))
    end, [<<"exception">>, <<"wrong_generation">>, <<"oversized">>, <<"missing_receipt">>, <<"forged_receipt">>]),
    {Id, C} = suspended_attempt(I, <<"protected-stop">>, #{<<"inspect_mode">> => <<"blocked">>, <<"inspect_outcome">> => <<"cancelled">>}),
    Wrong = (context())#{scope => (maps:get(scope, context()))#{tenant => <<"wrong">>}},
    ?assertMatch({error, #{code := not_found}}, loom_control:cancel_effect(I, Wrong, C)),
    ?assertMatch({error, #{code := stale_revision}}, loom_control:cancel_effect(I, context(), C#{expected_revision => 0})),
    ?assertMatch({error, #{code := attempt_not_reconcilable}}, loom_control:cancel_effect(I, context(), C#{step_id => <<"review">>})),
    ?assertMatch({error, #{code := invalid_input}}, loom_control:cancel_effect(I, context(), C#{outcome => cancelled})),
    ets:insert(Policy, {cancel_effect, deny}),
    ?assertMatch({error, #{code := forbidden}}, loom_control:cancel_effect(I, context(), C)),
    ets:delete(Policy, cancel_effect),
    {ok, _} = loom_control:cancel_effect(I, context(), C),
    Pid = inspection_worker(Id),
    ?assertMatch({error, #{code := reconciliation_in_progress}}, loom_control:reconcile(I, context(),
        C#{command_id => <<"inspect-in-flight">>, expected_revision => maps:get(revision, snapshot(I, Id))})),
    ets:insert(Policy, {cancel_effect_complete, deny}), Pid ! finish,
    E = await_inspection(I, Id, C, failed),
    ?assertEqual(forbidden, maps:get(error, maps:get(reconciliation, E))),
    %% Read/inspection permission cannot substitute for cancellation authority.
    ets:insert(Policy, {cancel_effect, deny}),
    NewC = C#{command_id => <<"inspect-after-cancel">>, expected_revision => maps:get(revision, snapshot(I, Id))},
    {ok, _} = loom_control:reconcile(I, context(), NewC),
    NewPid = inspection_worker(Id), NewPid ! finish,
    Settled = await_inspection(I, Id, C, checked),
    ?assertEqual(cancelled, maps:get(status, Settled)),
    ?assertEqual(maps:get(cancellation_requested_at_unix_ms, maps:get(reconciliation, E)),
        maps:get(cancellation_requested_at_unix_ms, maps:get(reconciliation, Settled)))
end) end}.

cancellation_unknown_and_legacy_test_() -> {timeout, 15, fun() -> with_instance(fun(I, _) ->
    lists:foreach(fun(Outcome) ->
        {Id, C} = suspended_attempt(I, atom_to_binary(Outcome), #{<<"inspect_outcome">> => atom_to_binary(Outcome)}),
        {ok, _} = loom_control:cancel_effect(I, context(), C),
        E = await_inspection(I, Id, C, checked),
        ?assertEqual(uncertain, maps:get(status, E)),
        ?assertEqual(Outcome, maps:get(outcome, maps:get(reconciliation, E))),
        ?assertEqual(suspended, maps:get(status, snapshot(I, Id)))
    end, [running, uncertain, safely_retryable]),
    {_, C} = suspended_attempt(I, <<"legacy-cancel">>, #{}),
    Store = loom_services:store(loom_instance:options(I)),
    {ok, E} = loom_store:get(Store, executions, maps:get(attempt_id, C)),
    Adapter = maps:remove(cancellation_supported, maps:get(adapter, E#execution.result)),
    loom_store:put(Store, executions, E#execution{result = (E#execution.result)#{adapter => Adapter}}),
    ?assertMatch({error, #{code := cancellation_unsupported}}, loom_control:cancel_effect(I, context(), C))
end) end}.

cancellation_timeout_test_() -> {timeout, 15, fun() -> with_instance(fun(I, _) ->
    {Id, C} = suspended_attempt(I, <<"cancel-timeout">>, #{<<"inspect_mode">> => <<"blocked">>}),
    {ok, Receipt} = loom_control:cancel_effect(I, context(), C), Pid = inspection_worker(Id),
    timer:sleep(5050), E = await_inspection(I, Id, C, failed),
    ?assertEqual(uncertain, maps:get(status, E)), ?assertNot(is_process_alive(Pid)),
    ?assertEqual({ok, Receipt}, loom_control:cancel_effect(I, context(), C)),
    receive {cancellation_started, Id, _} -> ok after 0 -> error(missing_request) end,
    receive {cancellation_started, Id, _} -> error(replayed_cancellation) after 30 -> ok end
end) end}.

cancellation_restart_test_() -> {timeout, 30, fun() -> with_postgres(fun() ->
    with_instance(#{storage => postgres_test}, fun(I, _) ->
        {Id, C} = suspended_attempt(I, <<"restart-cancel">>, #{<<"inspect_mode">> => <<"blocked">>, <<"inspect_outcome">> => <<"cancelled">>}),
        {ok, Receipt} = loom_control:cancel_effect(I, context(), C), Pid = inspection_worker(Id),
        receive {cancellation_started, Id, _} -> ok after 5000 -> error(missing_request) end,
        Options = loom_instance:options(I), stop(I), ?assertNot(is_process_alive(Pid)),
        Restart = (maps:with([operations, authorization], Options))#{id => maps:get(instance_id, Options), storage => postgres_test},
        {ok, I2} = loom_pg_test_instance:start_link(Restart), unlink(I2),
        try
            E = await_inspection(I2, Id, C, interrupted),
            ?assertEqual(uncertain, maps:get(status, E)),
            ?assert(is_integer(maps:get(cancellation_requested_at_unix_ms, maps:get(reconciliation, E)))),
            ?assertEqual({ok, Receipt}, loom_control:cancel_effect(I2, context(), C)),
            NewC = C#{command_id => <<"new-stop">>, expected_revision => maps:get(revision, snapshot(I2, Id))},
            ?assertMatch({error, #{code := effect_cancellation_requested}}, loom_control:cancel_effect(I2, context(), NewC)),
            receive {cancellation_started, Id, _} -> error(replayed_cancellation) after 50 -> ok end,
            {ok, _} = loom_control:reconcile(I2, context(), NewC),
            Inspector = inspection_worker(Id), Inspector ! finish,
            Settled = await_inspection(I2, Id, NewC, checked),
            ?assertEqual(cancelled, maps:get(status, Settled)),
            stop(I2), {ok, I3} = loom_pg_test_instance:start_link(Restart), unlink(I3),
            try
                ?assertEqual(cancelled, maps:get(status, await_inspection(I3, Id, C, checked))),
                ?assertEqual({ok, Receipt}, loom_control:cancel_effect(I3, context(), C)),
                ?assertEqual(suspended, maps:get(status, snapshot(I3, Id)))
            after stop(I3) end
        after stop(I2) end
    end)
end) end}.

cancel(Envelope, Request, Options = #{test_pid := TestPid}) ->
    TestPid ! {cancellation_started, maps:get(workflow_id, Envelope), Request},
    inspect(Envelope, Options).

inspection_limit_and_compatibility_test_() -> {timeout, 15, fun() -> with_instance(fun(I, _) ->
    {Id, C} = suspended_attempt(I, <<"bounded-checks">>, #{<<"inspect_outcome">> => <<"uncertain">>}),
    lists:foreach(fun(N) ->
        Cmd = C#{command_id => integer_to_binary(N), expected_revision => maps:get(revision, snapshot(I, Id))},
        {ok, _} = loom_control:reconcile(I, context(), Cmd),
        E = await_inspection(I, Id, Cmd, checked),
        ?assertEqual(N, maps:get(checks, maps:get(reconciliation, E)))
    end, lists:seq(1, 32)),
    ?assertMatch({error, #{code := reconciliation_limit_reached}}, loom_control:reconcile(I, context(),
        C#{expected_revision => maps:get(revision, snapshot(I, Id))})),
    ?assertMatch({error, #{code := invalid_input}}, loom_control:reconcile(I, context(), C#{result => #{}})),
    {OtherId, OtherC} = suspended_attempt(I, <<"old-adapter">>, #{}),
    Store = loom_services:store(loom_instance:options(I)),
    {ok, E} = loom_store:get(Store, executions, maps:get(attempt_id, OtherC)),
    loom_store:put(Store, executions, E#execution{result = maps:remove(adapter, E#execution.result)}),
    ?assertMatch({error, #{code := inspection_unsupported}}, loom_control:reconcile(I, context(), OtherC)),
    Adapter = maps:get(adapter, E#execution.result),
    loom_store:put(Store, executions, E#execution{result = (E#execution.result)#{adapter => Adapter#{protocol_version => 2}}}),
    ?assertMatch({error, #{code := inspection_unsupported}}, loom_control:reconcile(I, context(), OtherC)),
    loom_store:put(Store, executions, E#execution{result = (E#execution.result)#{adapter => Adapter#{module => loom_operation}}}),
    ?assertMatch({error, #{code := incompatible_adapter}}, loom_control:reconcile(I, context(), OtherC)),
    Intent = maps:get(intent, E#execution.result),
    loom_store:put(Store, executions, E#execution{result = (E#execution.result)#{intent => Intent#{schema_version => 2}}}),
    ?assertMatch({error, #{code := incompatible_adapter}}, loom_control:reconcile(I, context(), OtherC)),
    WrongIntent = Intent#{scope => (maps:get(scope, Intent))#{tenant => <<"other">>}},
    loom_store:put(Store, executions, E#execution{result = (E#execution.result)#{intent => WrongIntent}}),
    ?assertMatch({error, #{code := incompatible_adapter}}, loom_control:reconcile(I, context(), OtherC)),
    ?assertEqual(suspended, maps:get(status, snapshot(I, OtherId)))
end) end}.

inspection_fencing_test_() -> {timeout, 15, fun() -> with_instance(fun(I, _) ->
    {Id, C} = suspended_attempt(I, <<"fenced-check">>, #{<<"inspect_mode">> => <<"blocked">>, <<"inspect_outcome">> => <<"running">>}),
    {ok, _} = loom_control:reconcile(I, context(), C),
    First = inspection_worker(Id), First ! finish,
    E = await_inspection(I, Id, C, checked),
    S = snapshot(I, Id), Next = C#{command_id => <<"new-check">>, expected_revision => maps:get(revision, S)},
    {ok, _} = loom_control:reconcile(I, context(), Next),
    Second = inspection_worker(Id),
    %% A delayed duplicate from an earlier job must not finish this check.
    loom_instance:service(I, loom_reconciler) ! {inspected, First, {error, invalid_inspection}},
    Pending = await_inspection(I, Id, C, checking),
    ?assertEqual(maps:get(outcome, maps:get(reconciliation, E)), maps:get(outcome, maps:get(reconciliation, Pending))),
    ?assertEqual(2, maps:get(checks, maps:get(reconciliation, Pending))),
    Second ! finish,
    _ = await_inspection(I, Id, C, checked)
end) end}.

inspection_capacity_test_() -> {timeout, 15, fun() -> with_instance(fun(I, _) ->
    Active = [begin
        {Id, C} = suspended_attempt(I, integer_to_binary(N), #{<<"inspect_mode">> => <<"blocked">>}),
        {ok, _} = loom_control:reconcile(I, context(), C),
        {Id, C, inspection_worker(Id)}
    end || N <- lists:seq(1, 8)],
    {Id, C} = suspended_attempt(I, <<"ninth-check">>, #{}),
    ?assertMatch({error, #{code := reconciliation_busy}}, loom_control:reconcile(I, context(), C)),
    [{FirstId, FirstC, First} | Rest] = Active,
    First ! finish, _ = await_inspection(I, FirstId, FirstC, checked),
    {ok, _} = loom_control:reconcile(I, context(), C),
    _ = await_inspection(I, Id, C, checked),
    lists:foreach(fun({_, _, Pid}) -> Pid ! finish end, Rest)
end) end}.

scheduled_retry_test_() -> {timeout, 30, fun() ->
    Check = fun(I, _) ->
        {Id, C} = schedule_fixture(I, <<"scheduled">>, 1200),
        Parent = self(), [spawn(fun() -> Parent ! {scheduled, loom_control:schedule_retry(I, context(), C)} end) || _ <- lists:seq(1, 3)],
        Replies = [receive {scheduled, R} -> R after 5000 -> error(schedule_timeout) end || _ <- lists:seq(1, 3)],
        ?assertMatch([{ok, _}], lists:usort(Replies)),
        S = snapshot(I, Id),
        ?assertMatch(#{status := scheduled, count := 1}, schedule_view(S)),
        ?assertEqual(1, maps:get(attempt_count, hd(maps:get(steps, S)))),
        ?assertMatch({error, #{code := retry_already_scheduled}}, loom_control:retry(I, context(),
            (retry_command(S))#{command_id => <<"immediate">>})),
        ?assertMatch({error, #{code := idempotency_conflict}}, loom_control:schedule_retry(I, context(), C#{not_before_unix_ms => maps:get(not_before_unix_ms, C) + 1})),
        receive {retry_started, Id, _} -> error(early_retry) after 100 -> ok end,
        Envelope = receive {retry_started, Id, E} -> E after 5000 -> error(no_due_retry) end,
        ?assert(erlang:system_time(millisecond) >= maps:get(not_before_unix_ms, C)),
        ?assertMatch(#{generation := 2}, Envelope),
        After = await_status(I, Id, waiting_for_approval),
        ?assertMatch(#{status := started, count := 1}, schedule_view(After)),
        ?assertEqual(hd(Replies), loom_control:schedule_retry(I, context(), C)),
        ?assertEqual(1, length([E || E <- all_events(I, Id, 0, []), maps:get(type, E) =:= <<"workflow_retry_requested">>])),
        ?assertMatch({error, #{code := retry_schedule_not_pending}}, loom_control:cancel_retry(I, context(), cancel_schedule(After)))
    end,
    with_instance(Check), with_postgres(fun() -> with_instance(#{storage => postgres_test}, Check) end)
end}.

schedule_cancel_test_() -> {timeout, 20, fun() -> with_instance(fun(I, Policy) ->
    {Id, C} = schedule_fixture(I, <<"cancel-schedule">>, 800),
    {ok, Receipt} = loom_control:schedule_retry(I, context(), C),
    S = snapshot(I, Id), CC = cancel_schedule(S),
    ets:insert(Policy, {cancel_retry, deny}),
    ?assertMatch({error, #{code := forbidden}}, loom_control:cancel_retry(I, context(), CC)),
    ets:delete(Policy, cancel_retry),
    ?assertMatch({error, #{code := stale_revision}}, loom_control:cancel_retry(I, context(), CC#{expected_revision => 0})),
    ?assertMatch({error, #{code := retry_schedule_not_pending}}, loom_control:cancel_retry(I, context(), CC#{schedule_command_id => <<"other">>})),
    {ok, Cancelled} = loom_control:cancel_retry(I, context(), CC),
    ?assertEqual({ok, Cancelled}, loom_control:cancel_retry(I, context(), CC)),
    ?assertEqual({ok, Receipt}, loom_control:schedule_retry(I, context(), C)),
    receive {retry_started, Id, _} -> error(cancelled_schedule_dispatched) after 1500 -> ok end,
    ?assertMatch(#{status := cancelled}, schedule_view(snapshot(I, Id))),
    ?assertMatch(#{eligible := true}, maps:get(retry, maps:get(continuation, snapshot(I, Id))))
end) end}.

schedule_authority_and_time_test_() -> {timeout, 20, fun() -> with_instance(fun(I, Policy) ->
    {Id, C} = schedule_fixture(I, <<"schedule-authority">>, 800),
    lists:foreach(fun(Action) ->
        ets:insert(Policy, {Action, deny}),
        ?assertMatch({error, #{code := forbidden}}, loom_control:schedule_retry(I, context(), C)),
        ets:delete(Policy, Action)
    end, [retry, schedule_retry]),
    ?assertMatch({error, #{code := invalid_retry_time}}, loom_control:schedule_retry(I, context(), C#{not_before_unix_ms => 1})),
    Deadline = maps:get(deadline_unix_ms, maps:get(continuation, snapshot(I, Id))),
    ?assertMatch({error, #{code := invalid_retry_time}}, loom_control:schedule_retry(I, context(), C#{not_before_unix_ms => Deadline})),
    ?assertMatch({error, #{code := invalid_input}}, loom_control:schedule_retry(I, context(), C#{not_before_unix_ms => 1.5})),
    {ok, _} = loom_control:schedule_retry(I, context(), C),
    ets:insert(Policy, {schedule_retry, deny}),
    Blocked = await_schedule(I, Id, blocked),
    ?assertMatch(#{reason := forbidden}, schedule_view(Blocked)),
    ets:delete(Policy, schedule_retry),
    ?assertMatch({ok, _}, loom_control:schedule_retry(I, context(), C)),
    receive {retry_started, Id, _} -> error(revoked_schedule_dispatched) after 1100 -> ok end
end) end}.

schedule_current_evidence_test_() -> {timeout, 20, fun() -> with_instance(fun(I, _) ->
    {Id, C} = schedule_fixture(I, <<"schedule-evidence">>, 800),
    {ok, _} = loom_control:schedule_retry(I, context(), C),
    Store = loom_services:store(loom_instance:options(I)),
    {ok, E} = loom_store:get(Store, executions, maps:get(attempt_id, C)),
    R = E#execution.result,
    %% Model evidence superseded by a later failed inspection. The frozen
    %% scheduling command is not itself a retry-safe certificate.
    ok = loom_store:put(Store, executions, E#execution{result = R#{reconciliation => #{status => failed}}}),
    Blocked = await_schedule(I, Id, blocked),
    ?assertMatch(#{reason := attempt_not_retryable}, schedule_view(Blocked)),
    ?assertEqual(1, maps:get(attempt_count, hd(maps:get(steps, Blocked))))
end) end}.

schedule_deadline_test_() -> {timeout, 20, fun() -> with_instance(fun(I, _) ->
    {Id, C} = schedule_fixture(I, <<"schedule-expiry">>, 800),
    {ok, _} = loom_control:schedule_retry(I, context(), C),
    Store = loom_services:store(loom_instance:options(I)), {ok, P} = loom_store:get(Store, projects, Id),
    W = loom_workflow:metadata(P),
    ok = loom_store:put(Store, projects, P#project{planning_context = #{workflow => W#{deadline => 1}}}),
    ?assertMatch(#{reason := deadline_exceeded}, schedule_view(await_schedule(I, Id, blocked)))
end) end}.

%% Explicit PostgreSQL restart coverage, in addition to the retained Mnesia
%% fixtures. These run only under the database-owned native parity harness.
postgres_pending_restart_test_() -> case os:getenv("LOOM_PG_NATIVE_TEST") of
    "1" -> {timeout, 60, fun() ->
        lists:foreach(fun(Kind) -> with_instance(fun(I, _) ->
            O = loom_instance:options(I), Store = loom_services:store(O),
            {loom_store_pg, #{pool := Pool}} = Store,
            {Id, C} = case Kind of
                schedule -> schedule_fixture(I, <<"pg-restart-schedule">>, 3000);
                _ -> suspended_attempt(I, atom_to_binary(Kind), #{<<"inspect_mode">> => <<"blocked">>})
            end,
            Action = case Kind of schedule -> schedule_retry; _ -> Kind end,
            {ok, Receipt} = apply(loom_control, Action, [I, context(), C]),
            case Kind of schedule -> ok; _ ->
                _ = inspection_worker(Id),
                case Kind of cancel_effect -> receive {cancellation_started, Id, _} -> ok after 5000 -> error(missing_cancel) end; _ -> ok end
            end,
            stop(I),
            Restart = (maps:with([operations, authorization], O))#{id => maps:get(instance_id, O), storage => {postgres, Pool}},
            {ok, I2} = loom_instance:start_link(Restart), unlink(I2),
            try
                ?assertEqual({ok, Receipt}, apply(loom_control, Action, [I2, context(), C])),
                case Kind of
                    schedule ->
                        _ = await_status(I2, Id, waiting_for_approval),
                        receive {retry_started, Id, _} -> ok after 5000 -> error(retry_not_recovered) end,
                        receive {retry_started, Id, _} -> error(retry_replayed) after 1100 -> ok end,
                        ?assertEqual([], loom_store:due_retries(loom_services:store(loom_instance:options(I2)), erlang:system_time(millisecond), 16));
                    _ ->
                        E = await_inspection(I2, Id, C, interrupted),
                        ?assertEqual(uncertain, maps:get(status, E)),
                        ?assertEqual({[], done}, loom_store:reconciliation_page(loom_services:store(loom_instance:options(I2)), first, 128)),
                        receive {inspection_started, Id, _, _} -> error(inspection_replayed);
                            {cancellation_started, Id, _} -> error(cancel_replayed) after 200 -> ok end
                end
            after stop(I2) end
        end) end, [schedule, reconcile, cancel_effect])
    end};
    _ -> []
end.

schedule_restart_test_() -> {timeout, 30, fun() -> with_postgres(fun() ->
    with_instance(#{storage => postgres_test}, fun(I, _) ->
        {Id, C} = schedule_fixture(I, <<"schedule-restart">>, 1200),
        {ok, Receipt} = loom_control:schedule_retry(I, context(), C),
        O = loom_instance:options(I), stop(I), loom_pg_test_instance:checkpoint(),
        Restart = (maps:with([operations, authorization], O))#{id => maps:get(instance_id, O), storage => postgres_test},
        {ok, I2} = loom_pg_test_instance:start_link(Restart), unlink(I2),
        try
            ?assertEqual({ok, Receipt}, loom_control:schedule_retry(I2, context(), C)),
            After = await_status(I2, Id, waiting_for_approval),
            ?assertMatch(#{status := started, count := 1}, schedule_view(After)),
            receive {retry_started, Id, _} -> ok after 5000 -> error(restart_schedule_lost) end,
            receive {retry_started, Id, _} -> error(duplicate_schedule) after 1100 -> ok end
        after stop(I2) end
    end)
end) end}.

schedule_activation_interruption_test_() -> {timeout, 30, fun() -> with_postgres(fun() ->
    with_instance(#{storage => postgres_test}, fun(I, Policy) ->
        {Id, C} = schedule_fixture(I, <<"schedule-interruption">>, 800),
        {ok, Receipt} = loom_control:schedule_retry(I, context(), C),
        O = loom_instance:options(I), ets:insert(Policy, {schedule_retry, {pause, self()}}),
        lists:foreach(fun(_) -> receive {authorization_waiting, Pid} -> Pid ! continue_authorization
            after 5000 -> error(schedule_authorization_timeout) end end, [1, 2]),
        receive {authorization_waiting, Coordinator} -> exit(Coordinator, kill)
            after 5000 -> error(schedule_activation_timeout) end,
        ets:delete(Policy, schedule_retry),
        _ = await_schedule(I, Id, interrupted), stop(I), loom_pg_test_instance:checkpoint(),
        Restart = (maps:with([operations, authorization], O))#{id => maps:get(instance_id, O), storage => postgres_test},
        {ok, I2} = loom_pg_test_instance:start_link(Restart), unlink(I2),
        try
            S = await_status(I2, Id, suspended),
            ?assertMatch(#{status := interrupted, count := 1}, schedule_view(S)),
            ?assertEqual({ok, Receipt}, loom_control:schedule_retry(I2, context(), C)),
            receive {retry_started, Id, _} -> error(interrupted_schedule_replayed) after 1100 -> ok end,
            ?assertEqual(1, maps:get(attempt_count, hd(maps:get(steps, snapshot(I2, Id))))),
            {ok, _} = loom_control:retry(I2, context(), (retry_command(S))#{command_id => <<"fresh-after-schedule">>}),
            _ = await_status(I2, Id, waiting_for_approval),
            receive {retry_started, Id, _} -> ok after 5000 -> error(fresh_retry_timeout) end
        after stop(I2) end
    end)
end) end}.

schedule_dispatch_revocation_test_() -> {timeout, 20, fun() -> with_instance(fun(I, Policy) ->
    {Id, C} = schedule_fixture(I, <<"schedule-dispatch-revoked">>, 800),
    {ok, _} = loom_control:schedule_retry(I, context(), C),
    ets:insert(Policy, {schedule_retry, {pause, self()}}),
    lists:foreach(fun(_) -> receive {authorization_waiting, Pid} -> Pid ! continue_authorization
        after 5000 -> error(schedule_authorization_timeout) end end, [1, 2, 3]),
    %% Revocation after the pre-intent check must still block invocation.
    receive {authorization_waiting, Scheduler} ->
        ets:insert(Policy, {schedule_retry, deny}), Scheduler ! continue_authorization
    after 5000 -> error(schedule_dispatch_timeout) end,
    _ = await_status(I, Id, failed),
    receive {retry_started, Id, _} -> error(revoked_schedule_invoked) after 30 -> ok end
end) end}.

schedule_limit_test_() -> {timeout, 20, fun() -> with_instance(fun(I, _) ->
    {Id, C} = schedule_fixture(I, <<"bounded-schedules">>, 10000),
    lists:foreach(fun(N) ->
        S = snapshot(I, Id), Suffix = integer_to_binary(N),
        Next = C#{command_id => <<"schedule-", Suffix/binary>>, expected_revision => maps:get(revision, S)},
        {ok, _} = loom_control:schedule_retry(I, context(), Next),
        Cancel = (cancel_schedule(snapshot(I, Id)))#{command_id => <<"cancel-", Suffix/binary>>},
        {ok, _} = loom_control:cancel_retry(I, context(), Cancel)
    end, lists:seq(1, 32)),
    Final = snapshot(I, Id),
    ?assertMatch(#{status := cancelled, count := 32, limit := 32}, schedule_view(Final)),
    ?assertMatch({error, #{code := retry_schedule_limit_reached}}, loom_control:schedule_retry(I, context(),
        C#{command_id => <<"exhausted">>, expected_revision => maps:get(revision, Final)})),
    ?assertEqual(1, maps:get(attempt_count, hd(maps:get(steps, Final))))
end) end}.

schedule_budget_test_() -> {timeout, 20, fun() -> with_budget(#{capacity => #{max_outstanding => 1}}, fun(I, _) ->
    {Id, C} = budget_attempt(I, <<"delayed-budget">>, #{<<"inspect_outcome">> => <<"safely_retryable">>}),
    {ok, _} = loom_control:reconcile(I, context(), C), _ = await_inspection(I, Id, C, checked),
    Schedule = (retry_command(snapshot(I, Id)))#{not_before_unix_ms => erlang:system_time(millisecond) + 200},
    {ok, _} = loom_control:schedule_retry(I, context(), Schedule),
    Before = snapshot(I, Id), [A] = maps:get(attempts, hd(maps:get(steps, Before))),
    ?assertMatch(#{status := reserved}, maps:get(budget, A)),
    After = await_status(I, Id, failed), [Old, New] = maps:get(attempts, hd(maps:get(steps, After))),
    ?assertMatch(#{status := started}, schedule_view(After)),
    ?assertMatch(#{status := reserved, usage_microunits := null}, maps:get(budget, Old)),
    ?assertMatch(#{status := denied, reason := instance_budget_exhausted}, maps:get(budget, New)),
    receive {submission_started, Id, _, _} -> error(schedule_overspent) after 30 -> ok end
end) end}.

schedule_fixture(I, Name, Delay) ->
    {Id, C} = suspended_attempt(I, Name, #{<<"inspect_outcome">> => <<"safely_retryable">>,
        <<"retry_success">> => true, <<"resume_review">> => true}),
    ?assertMatch({error, #{code := attempt_not_retryable}}, loom_control:schedule_retry(I, context(),
        C#{not_before_unix_ms => erlang:system_time(millisecond) + Delay})),
    {ok, _} = loom_control:reconcile(I, context(), C), _ = await_inspection(I, Id, C, checked),
    {Id, (retry_command(snapshot(I, Id)))#{not_before_unix_ms => erlang:system_time(millisecond) + Delay}}.
schedule_view(S) -> maps:get(retry_schedule, maps:get(continuation, S)).
await_schedule(I, Id, Status) -> await(fun() ->
    S = snapshot(I, Id), case maps:get(status, schedule_view(S)) of Status -> {ok, S}; _ -> false end end).
cancel_schedule(S) ->
    (resume_command(S))#{command_id => <<"cancel-schedule">>, schedule_command_id => maps:get(command_id, schedule_view(S))}.

explicit_retry_test_() -> {timeout, 30, fun() ->
    Check = fun(I, Policy) ->
        {Id, C} = suspended_attempt(I, <<"retry-safe">>, #{<<"inspect_outcome">> => <<"safely_retryable">>,
            <<"retry_success">> => true, <<"resume_review">> => true}),
        ?assertMatch({error, #{code := attempt_not_retryable}}, loom_control:retry(I, context(), C)),
        {ok, _} = loom_control:reconcile(I, context(), C),
        BeforeEvidence = await_inspection(I, Id, C, checked), Before = snapshot(I, Id), RC = retry_command(Before),
        ?assertMatch(#{retry := #{eligible := true, next_attempt := 2}, eligible := false}, maps:get(continuation, Before)),
        ets:insert(Policy, {retry, deny}),
        ?assertMatch({error, #{code := forbidden}}, loom_control:retry(I, context(), RC)),
        ets:delete(Policy, retry),
        ?assertMatch({error, #{code := stale_revision}}, loom_control:retry(I, context(), RC#{expected_revision => 0})),
        ?assertMatch({error, #{code := attempt_not_retryable}}, loom_control:retry(I, context(), RC#{step_id => <<"review">>})),
        ?assertMatch({error, #{code := invalid_input}}, loom_control:retry(I, context(), RC#{input => #{}})),
        ?assertMatch({error, #{code := idempotency_conflict}}, loom_control:retry(I, context(), RC#{command_id => maps:get(command_id, C)})),
        Parent = self(), [spawn(fun() -> Parent ! {retry_reply, loom_control:retry(I, context(), RC)} end) || _ <- lists:seq(1, 3)],
        Replies = [receive {retry_reply, R} -> R after 5000 -> error(retry_timeout) end || _ <- lists:seq(1, 3)],
        ?assertMatch([{ok, _}], lists:usort(Replies)),
        After = await_status(I, Id, waiting_for_approval),
        [Old, New] = maps:get(attempts, hd(maps:get(steps, After))),
        ?assertEqual(superseded, maps:get(status, Old)), ?assertEqual(2, maps:get(number, New)),
        ?assertMatch(#{status := released}, maps:get(capacity, Old)),
        ?assertEqual(maps:get(output, BeforeEvidence), maps:get(output, evidence(I, Id, C))),
        ?assertMatch(#{status := retry}, maps:get(retry, New)),
        ?assertEqual(maps:get(deadline_unix_ms, maps:get(continuation, Before)), maps:get(deadline_unix_ms, maps:get(continuation, After))),
        Envelope = receive {retry_started, Id, E} -> E after 5000 -> error(no_retry_dispatch) end,
        ?assertMatch(#{generation := 2, retry_of := #{generation := 1, receipt_ref := <<"verified-inspection">>}}, Envelope),
        ?assertEqual(maps:get(attempt_id, C), maps:get(attempt_id, maps:get(retry_of, Envelope))),
        ?assertNotEqual(maps:get(attempt_id, C), maps:get(operation_id, Envelope)),
        ?assertEqual(hd(Replies), loom_control:retry(I, context(), RC)),
        ?assertMatch({error, #{code := idempotency_conflict}}, loom_control:retry(I, context(), RC#{expected_revision => 0})),
        ets:insert(Policy, {retry, deny}),
        ?assertMatch({error, #{code := forbidden}}, loom_control:retry(I, context(), RC)),
        Events = all_events(I, Id, 0, []),
        ?assertEqual(1, length([E || E <- Events, maps:get(type, E) =:= <<"workflow_retry_requested">>]))
    end,
    with_instance(Check), with_postgres(fun() -> with_instance(#{storage => postgres_test}, Check) end)
end}.

retry_rejects_unverified_test_() -> {timeout, 30, fun() -> with_instance(fun(I, _) ->
    lists:foreach(fun(Outcome) ->
        {Id, C} = suspended_attempt(I, Outcome, #{<<"inspect_outcome">> => Outcome}),
        {ok, _} = loom_control:reconcile(I, context(), C), _ = await_inspection(I, Id, C, checked),
        ?assertMatch({error, #{code := attempt_not_retryable}}, loom_control:retry(I, context(),
            C#{command_id => <<"retry">>, expected_revision => maps:get(revision, snapshot(I, Id))}))
    end, [<<"running">>, <<"uncertain">>, <<"failed">>, <<"cancelled">>, <<"completed">>])
end) end}.

retry_budget_test_() -> {timeout, 30, fun() ->
    lists:foreach(fun(Usage) -> with_budget(#{capacity => #{max_outstanding => 1}}, fun(I, Policy) ->
        Input = #{<<"inspect_usage">> => 25},
        case Usage of unknown -> ets:insert(Policy, {settle_usage, deny}); _ -> ok end,
        {Id, C} = budget_attempt(I, <<"retry-budget">>, Input#{<<"inspect_outcome">> => <<"safely_retryable">>}),
        {ok, _} = loom_control:reconcile(I, context(), C), _ = await_inspection(I, Id, C, checked),
        {ok, _} = loom_control:retry(I, context(), retry_command(snapshot(I, Id))),
        Expected = case Usage of unknown -> failed; _ -> suspended end,
        S = await_status(I, Id, Expected), [Old, New] = maps:get(attempts, hd(maps:get(steps, S))),
        ?assertEqual(superseded, maps:get(status, Old)),
        ?assertMatch(#{status := released}, maps:get(capacity, Old)),
        case Usage of
            unknown ->
                ?assertMatch(#{status := reserved, usage_microunits := null}, maps:get(budget, Old)),
                ?assertMatch(#{status := denied, reason := instance_budget_exhausted}, maps:get(budget, New)),
                ets:delete(Policy, settle_usage),
                Late = C#{command_id => <<"late-retry-usage">>, expected_revision => maps:get(revision, S)},
                {ok, _} = loom_control:reconcile(I, context(), Late),
                Settled = await_inspection(I, Id, Late, checked),
                ?assertEqual(superseded, maps:get(status, Settled)),
                ?assertMatch(#{status := settled, usage_microunits := 25}, maps:get(budget, Settled));
            _ ->
                ?assertMatch(#{status := settled, usage_microunits := 25}, maps:get(budget, Old)),
                ?assertMatch(#{status := reserved, reserved_microunits := 60}, maps:get(budget, New)),
                _ = submitted_worker(Id)
        end
    end) end, [unknown, 25])
end}.

retry_activation_restart_test_() -> {timeout, 30, fun() -> with_postgres(fun() ->
    with_instance(#{storage => postgres_test}, fun(I, Policy) ->
        {Id, C} = suspended_attempt(I, <<"retry-activation-crash">>, #{<<"inspect_outcome">> => <<"safely_retryable">>,
            <<"retry_success">> => true, <<"resume_review">> => true}),
        {ok, _} = loom_control:reconcile(I, context(), C), _ = await_inspection(I, Id, C, checked),
        RC = retry_command(snapshot(I, Id)), Parent = self(), O = loom_instance:options(I),
        ets:insert(Policy, {retry, {pause, Parent}}),
        spawn(fun() -> Parent ! {retry_interrupted, loom_control:retry(I, context(), RC)} end),
        lists:foreach(fun(_) -> receive {authorization_waiting, Pid} -> Pid ! continue_authorization
            after 5000 -> error(retry_authorization_timeout) end end, [1, 2]),
        receive {authorization_waiting, Coordinator} -> exit(Coordinator, kill)
            after 5000 -> error(activation_timeout) end,
        Reply = receive {retry_interrupted, R} -> R after 5000 -> error(retry_timeout) end,
        ?assertMatch({ok, _}, Reply), ets:delete(Policy, retry),
        _ = await_status(I, Id, suspended), stop(I), loom_pg_test_instance:checkpoint(),
        Restart = (maps:with([operations, authorization], O))#{id => maps:get(instance_id, O), storage => postgres_test},
        {ok, I2} = loom_pg_test_instance:start_link(Restart), unlink(I2),
        try
            S = await_status(I2, Id, suspended),
            ?assertMatch(#{eligible := false, count := 1, retry := #{eligible := true}}, maps:get(continuation, S)),
            ?assertEqual(1, maps:get(attempt_count, hd(maps:get(steps, S)))),
            ?assertEqual(Reply, loom_control:retry(I2, context(), RC)),
            ?assertMatch({error, #{code := incomplete_operation}}, loom_control:resume(I2, context(), resume_command(S))),
            {ok, _} = loom_control:retry(I2, context(), (retry_command(S))#{command_id => <<"fresh-retry">>}),
            After = await_status(I2, Id, waiting_for_approval),
            ?assertEqual(2, maps:get(attempt_count, hd(maps:get(steps, After)))),
            receive {retry_started, Id, _} -> ok after 5000 -> error(no_retry) end,
            receive {retry_started, Id, _} -> error(duplicate_retry) after 30 -> ok end
        after stop(I2) end
    end)
end) end}.

retry_dispatch_revocation_test_() -> {timeout, 30, fun() -> with_instance(fun(I, Policy) ->
    {Id, C} = suspended_attempt(I, <<"retry-revoked">>, #{<<"inspect_outcome">> => <<"safely_retryable">>, <<"retry_success">> => true}),
    {ok, _} = loom_control:reconcile(I, context(), C), _ = await_inspection(I, Id, C, checked),
    RC = retry_command(snapshot(I, Id)), Parent = self(),
    ets:insert(Policy, {retry, {pause, Parent}}),
    spawn(fun() -> Parent ! {retry_accepted, loom_control:retry(I, context(), RC)} end),
    lists:foreach(fun(_) -> receive {authorization_waiting, Pid} -> Pid ! continue_authorization
        after 5000 -> error(retry_authorization_timeout) end end, [1, 2, 3]),
    %% Revoke after the scheduler's pre-intent check. The worker must independently
    %% recheck retry authority before invoking the registered operation.
    receive {authorization_waiting, Scheduler} ->
        ets:insert(Policy, {retry, deny}), Scheduler ! continue_authorization
    after 5000 -> error(dispatch_authorization_timeout) end,
    receive {retry_accepted, R} -> ?assertMatch({ok, _}, R) after 5000 -> error(retry_timeout) end,
    _ = await_status(I, Id, failed),
    receive {retry_started, Id, _} -> error(revoked_retry_dispatched) after 30 -> ok end
end) end}.

retry_attempt_limit_test_() -> {timeout, 20, fun() -> with_instance(fun(I, _) ->
    {Id, C} = suspended_attempt(I, <<"retry-limits">>, #{<<"inspect_outcome">> => <<"safely_retryable">>}),
    {ok, _} = loom_control:reconcile(I, context(), C), _ = await_inspection(I, Id, C, checked),
    {ok, _} = loom_control:retry(I, context(), retry_command(snapshot(I, Id))),
    _ = receive {retry_started, Id, E} -> E after 5000 -> error(retry_timeout) end,
    S = await_status(I, Id, suspended), [_, New] = maps:get(attempts, hd(maps:get(steps, S))),
    NextC = C#{command_id => <<"inspect-second">>, expected_revision => maps:get(revision, S), attempt_id => maps:get(attempt_id, New)},
    {ok, _} = loom_control:reconcile(I, context(), NextC), _ = await_inspection(I, Id, NextC, checked),
    After = snapshot(I, Id),
    ?assertMatch(#{retry := #{eligible := false, reason := attempt_limit_reached}}, maps:get(continuation, After)),
    ?assertMatch({error, #{code := attempt_limit_reached}}, loom_control:retry(I, context(), (retry_command(After))#{command_id => <<"third">>})),
    ?assertMatch({error, #{code := attempt_not_retryable}}, loom_control:retry(I, context(),
        C#{command_id => <<"old-attempt">>, expected_revision => maps:get(revision, After)}))
end) end}.

retry_step_limit_test_() -> {timeout, 20, fun() -> with_budget(#{}, fun(I, _) ->
    Cmd = budget_submission(<<"one-step-limit">>, #{<<"inspect_outcome">> => <<"safely_retryable">>, <<"inspect_usage">> => 0}),
    D = maps:get(definition, Cmd),
    {ok, #{workflow_id := Id}} = loom_control:submit(I, context(), Cmd#{definition => D#{limits => (maps:get(limits, D))#{max_steps => 1}}}),
    S = await_status(I, Id, suspended), _ = submitted_worker(Id), [A] = maps:get(attempts, hd(maps:get(steps, S))),
    C = #{schema_version => 1, command_id => <<"check">>, workflow_id => Id, expected_revision => maps:get(revision, S),
        step_id => <<"draft">>, attempt_id => maps:get(attempt_id, A)},
    {ok, _} = loom_control:reconcile(I, context(), C), _ = await_inspection(I, Id, C, checked),
    ?assertMatch({error, #{code := step_limit_reached}}, loom_control:retry(I, context(), retry_command(snapshot(I, Id))))
end) end}.

retry_command(S) ->
    #{step_id := Step, attempt_id := Attempt} = maps:get(retry, maps:get(continuation, S)),
    #{schema_version => 1, command_id => <<"retry-command">>, workflow_id => maps:get(workflow_id, S),
        expected_revision => maps:get(revision, S), step_id => Step, attempt_id => Attempt}.

continuation_test_() -> {timeout, 30, fun() ->
    Check = fun(I, Policy) ->
        {Id, C} = suspended_attempt(I, <<"continue">>, #{<<"resume_review">> => true}),
        ?assertMatch({error, #{code := incomplete_operation}}, loom_control:resume(I, context(), resume_command(snapshot(I, Id)))),
        {ok, _} = loom_control:reconcile(I, context(), C),
        _ = await_inspection(I, Id, C, checked),
        Before = snapshot(I, Id), RC = resume_command(Before),
        ?assertMatch(#{eligible := true, count := 0, pending_operations := 1}, maps:get(continuation, Before)),
        ?assertEqual(suspended, maps:get(status, Before)),
        ets:insert(Policy, {resume, deny}),
        ?assertMatch({error, #{code := forbidden}}, loom_control:resume(I, context(), RC)),
        ets:delete(Policy, resume),
        ?assertMatch({error, #{code := stale_revision}}, loom_control:resume(I, context(), RC#{expected_revision => 0})),
        {ok, Receipt} = loom_control:resume(I, context(), RC),
        After = await_step(I, Id, <<"accept">>, waiting_gate),
        [Draft, Review, Gate] = maps:get(steps, After),
        ?assertEqual(hd(maps:get(steps, Before)), Draft),
        ?assertEqual(1, maps:get(attempt_count, Review)),
        ?assertEqual(maps:get(deadline_unix_ms, maps:get(continuation, Before)), maps:get(deadline_unix_ms, maps:get(continuation, After))),
        ?assertMatch(#{count := 1, status := activated}, maps:get(continuation, After)),
        ?assertEqual({ok, Receipt}, loom_control:resume(I, context(), RC)),
        ?assertMatch({error, #{code := idempotency_conflict}}, loom_control:resume(I, context(), RC#{expected_revision => 0})),
        {ok, _} = loom_control:decide_gate(I, context(), decision(After, Gate, approve)),
        _ = await_status(I, Id, completed),
        Events = all_events(I, Id, 0, []),
        ?assertEqual(1, length([E || E <- Events, maps:get(type, E) =:= <<"workflow_resumed">>]))
    end,
    with_instance(Check),
    with_postgres(fun() -> with_instance(#{storage => postgres_test}, Check) end)
end}.

continuation_all_completed_test_() -> {timeout, 30, fun() ->
    Check = fun(I, _) ->
        Cmd = submission(<<"resume-finished">>, #{<<"mode">> => <<"uncertain">>}),
        D = maps:get(definition, Cmd), [Only | _] = maps:get(steps, D),
        {ok, #{workflow_id := Id}} = loom_control:submit(I, context(), Cmd#{definition => D#{steps => [Only]}}),
        S = await_status(I, Id, suspended), [Step] = maps:get(steps, S), [Attempt] = maps:get(attempts, Step),
        C = #{schema_version => 1, command_id => <<"inspect-final">>, workflow_id => Id,
            expected_revision => maps:get(revision, S), step_id => maps:get(id, Step), attempt_id => maps:get(attempt_id, Attempt)},
        {ok, _} = loom_control:reconcile(I, context(), C), _ = await_inspection(I, Id, C, checked),
        Before = snapshot(I, Id), ?assertEqual(suspended, maps:get(status, Before)),
        RC = resume_command(Before), {ok, Receipt} = loom_control:resume(I, context(), RC),
        Done = await_status(I, Id, completed),
        ?assertEqual(maps:get(steps, Before), maps:get(steps, Done)),
        ?assertEqual({ok, Receipt}, loom_control:resume(I, context(), RC)),
        ?assertEqual(1, maps:get(attempt_count, hd(maps:get(steps, Done)))),
        Events = all_events(I, Id, 0, []),
        ?assertEqual(1, length([E || E <- Events, maps:get(type, E) =:= <<"workflow_resumed">>]))
    end,
    with_instance(Check), with_postgres(fun() -> with_instance(#{storage => postgres_test}, Check) end)
end}.

continuation_unresolved_test_() -> {timeout, 30, fun() -> with_instance(fun(I, _) ->
    lists:foreach(fun(Outcome) ->
        {Id, C} = suspended_attempt(I, atom_to_binary(Outcome), #{<<"inspect_outcome">> => atom_to_binary(Outcome)}),
        {ok, _} = loom_control:reconcile(I, context(), C),
        _ = await_inspection(I, Id, C, checked),
        ?assertMatch({error, #{code := incomplete_operation}}, loom_control:resume(I, context(), resume_command(snapshot(I, Id))))
    end, [running, uncertain, failed, cancelled, safely_retryable])
end) end}.

continuation_activation_interruption_test_() -> {timeout, 30, fun() -> with_postgres(fun() ->
    with_instance(#{storage => postgres_test}, fun(I, Policy) ->
        {Id, C} = suspended_attempt(I, <<"resume-activation-crash">>, #{<<"resume_review">> => true}),
        {ok, _} = loom_control:reconcile(I, context(), C), _ = await_inspection(I, Id, C, checked),
        S = snapshot(I, Id), RC = resume_command(S), Parent = self(),
        ets:insert(Policy, {resume, {pause, Parent}}),
        spawn(fun() -> Parent ! {activation_reply, loom_control:resume(I, context(), RC)} end),
        %% First authorization precedes teardown; second precedes the durable request.
        lists:foreach(fun(_) -> receive {authorization_waiting, Pid} -> Pid ! continue_authorization
            after 5000 -> error(resume_authorization_timeout) end end, [1, 2]),
        %% The third authorization runs in the new coordinator after request commit.
        receive {authorization_waiting, Coordinator} -> exit(Coordinator, kill)
            after 5000 -> error(activation_timeout) end,
        Receipt = receive {activation_reply, R} -> R after 5000 -> error(resume_reply_timeout) end,
        ?assertMatch({ok, #{accepted := true}}, Receipt),
        ets:delete(Policy, resume),
        Interrupted = await_status(I, Id, suspended),
        ?assertMatch(#{status := interrupted, count := 1, attempts_used := 1}, maps:get(continuation, Interrupted)),
        ?assertEqual(Receipt, loom_control:resume(I, context(), RC)),
        {ok, _} = loom_control:resume(I, context(), (resume_command(Interrupted))#{command_id => <<"fresh-resume">>}),
        _ = await_status(I, Id, waiting_for_approval)
    end)
end) end}.

upgrade_compatibility_test_() -> {timeout, 40, fun() -> with_postgres(fun() ->
    with_instance(#{storage => postgres_test}, fun(I, Policy) ->
        {Unknown, UC} = suspended_attempt(I, <<"upgrade-unknown">>, #{}),
        {Ready, RC} = suspended_attempt(I, <<"upgrade-ready">>, #{<<"resume_review">> => true}),
        {ok, _} = loom_control:reconcile(I, context(), RC),
        _ = await_inspection(I, Ready, RC, checked), _ = inspection_worker(Ready),
        Before = snapshot(I, Ready), Options = loom_instance:options(I),
        Store = loom_services:store(Options), OriginalExecutions = lists:sort(loom_store:list(Store, executions)),
        {ok, OriginalProject} = loom_store:get(Store, projects, Ready),
        Base = (maps:with([operations, authorization], Options))#{id => maps:get(instance_id, Options), storage => postgres_test},
        Registry = maps:get(operations, Base), Key = {<<"fixture.draft">>, <<"1">>}, Entry = maps:get(Key, Registry),
        stop(I),
        Changes = [
            {Base#{operations => maps:remove(Key, Registry)}, true},
            {Base#{operations => (maps:remove(Key, Registry))#{{<<"fixture.draft">>, <<"2">>} => Entry}}, true},
            {Base#{operations => Registry#{Key => Entry#{module => loom_repair_tests}}}, true},
            {Base#{operations => Registry#{Key => Entry#{effect => billable}}}, true},
            {Base#{operations => Registry#{Key => Entry#{dispatch => submit}}}, true},
            {Base#{operations => Registry#{Key => Entry#{reserve_microunits => 0}}}, false},
            {Base#{authorization => #{module => loom_repair_tests, options => #{policy => Policy}}}, false}
        ],
        lists:foreach(fun({Changed, InspectionBlocked}) ->
            {ok, Next} = loom_pg_test_instance:start_link(Changed), unlink(Next),
            try
                ok = gen_server:call(loom_instance:service(Next, loom_instance_recovery), ready),
                S = snapshot(Next, Ready),
                ?assertEqual(suspended, maps:get(status, S)),
                ?assertMatch(#{eligible := false, reason := incompatible_resume_contract}, maps:get(continuation, S)),
                ?assertMatch({error, #{code := incompatible_resume_contract}}, loom_control:resume(Next, context(), resume_command(S))),
                case InspectionBlocked of true ->
                    ?assertMatch({error, #{code := incompatible_adapter}}, loom_control:reconcile(Next, context(), UC)); false -> ok end,
                ?assertEqual({ok, OriginalProject}, loom_store:get(loom_services:store(loom_instance:options(Next)), projects, Ready)),
                ?assertEqual(OriginalExecutions, lists:sort(loom_store:list(loom_services:store(loom_instance:options(Next)), executions)))
            after stop(Next) end
        end, Changes),
        %% Current policy may revoke a compatible deployment; restoring authority
        %% permits explicit continuation, never automatic dispatch on startup.
        %% A changed boot budget no longer overrides the persisted disabled mode.
        {ok, Last} = loom_pg_test_instance:start_link(Base#{event_history_limit => 2, budget_microunits => 100}), unlink(Last),
        try
            ?assertMatch({ok, #{enabled := false, budget_microunits := null}},
                loom_query:budget(Last, context(), #{schema_version => 1})),
            Same = snapshot(Last, Ready),
            ?assertEqual(maps:get(definition_version, Before), maps:get(definition_version, Same)),
            ?assertEqual(maps:get(policy_version, Before), maps:get(policy_version, Same)),
            ?assertEqual(maps:get(deadline_unix_ms, Before), maps:get(deadline_unix_ms, Same)),
            ?assertEqual(maps:get(event_history, Before), maps:get(event_history, Same)),
            ?assertEqual(OriginalExecutions, lists:sort(loom_store:list(loom_services:store(loom_instance:options(Last)), executions))),
            ets:insert(Policy, {resume, deny}),
            ?assertMatch({error, #{code := forbidden}}, loom_control:resume(Last, context(), resume_command(Same))),
            ets:delete(Policy, resume),
            {ok, _} = loom_control:resume(Last, context(), resume_command(Same)),
            _ = await_status(Last, Ready, waiting_for_approval),
            ?assertEqual(suspended, maps:get(status, snapshot(Last, Unknown))),
            ?assertEqual(1, maps:get(attempt_count, hd(maps:get(steps, snapshot(Last, Ready)))))
        after stop(Last) end
    end)
end) end}.

continuation_boundaries_test_() -> {timeout, 30, fun() -> with_instance(fun(I, _) ->
    {Id, C} = suspended_attempt(I, <<"resume-boundaries">>, #{}),
    {ok, _} = loom_control:reconcile(I, context(), C), _ = await_inspection(I, Id, C, checked),
    O = loom_instance:options(I), Store = loom_services:store(O),
    {ok, P} = loom_store:get(Store, projects, Id), W = loom_workflow:metadata(P),
    Limits = maps:get(limits, maps:get(definition, W)),
    Cases = [{maps:remove(resume_contract, W), resume_contract_unavailable},
        {W#{resume_contract => #{}}, incompatible_resume_contract},
        {W#{deadline => erlang:system_time(millisecond) - 1}, deadline_exceeded},
        {W#{continuation => #{count => 32}}, resume_limit_reached}],
    lists:foreach(fun({Changed, Reason}) ->
        ok = loom_store:put(Store, projects, P#project{planning_context = #{workflow => Changed}}),
        S = snapshot(I, Id),
        ?assertEqual(Reason, maps:get(reason, maps:get(continuation, S))),
        ?assertEqual({error, #{schema_version => 1, code => Reason}}, loom_control:resume(I, context(), resume_command(S)))
    end, Cases),
    ok = loom_store:put(Store, projects, P),
    Reviewed = snapshot(I, Id),
    %% A deliberately corrupted definition cannot produce a public digest/snapshot.
    %% Inspect the continuation guard directly and submit the last reviewed revision.
    Exhausted = P#project{planning_context = #{workflow => W#{definition =>
        (maps:get(definition, W))#{limits => Limits#{max_steps => 1}}}}},
    ok = loom_store:put(Store, projects, Exhausted),
    ?assertMatch(#{reason := step_limit_reached}, loom_continuation:projection(Exhausted, O)),
    ?assertMatch({error, #{code := step_limit_reached}}, loom_control:resume(I, context(), resume_command(Reviewed))),
    ok = loom_store:put(Store, projects, P),
    %% A completed operation does not make a rejected gate reusable.
    [Gate] = loom_store:list_by(Store, tasks, fun(T) -> T#task.project_id =:= Id andalso T#task.worker_type =:= gate end),
    ok = loom_store:put(Store, tasks, Gate#task{status = rejected}),
    ?assertMatch({error, #{code := incomplete_operation}}, loom_control:resume(I, context(), resume_command(snapshot(I, Id))))
end) end}.

continuation_queued_restart_test_() -> {timeout, 30, fun() -> with_postgres(fun() ->
    with_instance(#{storage => postgres_test, capacity => #{max_workers => 1}}, fun(I, _) ->
        {ok, #{workflow_id := Owner}} = loom_control:submit(I, context(), submission(<<"resume-owner">>, #{<<"mode">> => <<"delayed">>})),
        _ = worker(Owner),
        {ok, #{workflow_id := Id}} = loom_control:submit(I, context(), submission(<<"resume-queued">>, #{<<"mode">> => <<"delayed">>})),
        O = loom_instance:options(I), Store = loom_services:store(O),
        await(fun() -> case loom_store:list_by(Store, executions, fun(E) -> E#execution.project_id =:= Id andalso E#execution.status =:= queued end) of
            [_] -> {ok, true}; _ -> false end end),
        stop(I), loom_pg_test_instance:checkpoint(),
        %% Explicit: automatic recovery would keep the queued attempt and go on.
        Restart = (maps:with([operations, authorization], O))#{id => maps:get(instance_id, O), storage => postgres_test,
            restart_recovery => explicit},
        {ok, I2} = loom_pg_test_instance:start_link(Restart), unlink(I2),
        try
            %% Recovery publishes suspended state during init, before the queued
            %% coordinator bootstrap settles it. Drain both before fixture edits
            %% and revision-bound commands, rather than racing that final write.
            ok = gen_server:call(loom_instance:service(I2, loom_instance_recovery), ready),
            {ok, RecoveredSup} = loom_project_sup_sup:project_pid(loom_instance:service(I2, loom_project_sup_sup), Id),
            {loom_project_coordinator, RecoveredCoordinator, _, _} = lists:keyfind(loom_project_coordinator, 1,
                supervisor:which_children(RecoveredSup)),
            _ = loom_project_coordinator:get_status(RecoveredCoordinator),
            S = await_status(I2, Id, suspended),
            ?assertMatch(#{eligible := true, attempts_used := 1}, maps:get(continuation, S)),
            NewStore = loom_services:store(loom_instance:options(I2)),
            {ok, P} = loom_store:get(NewStore, projects, Id), W = loom_workflow:metadata(P),
            D = maps:get(definition, W), L = maps:get(limits, D),
            Limit = fun(Max) -> ok = loom_store:put(NewStore, projects,
                P#project{planning_context = #{workflow => W#{definition => D#{limits => L#{max_attempts => Max}}}}}) end,
            %% The queued attempt never started: it does not use up the step's only one.
            Limit(1), ?assertMatch(#{eligible := true}, maps:get(continuation, snapshot(I2, Id))),
            Limit(0), ?assertMatch({error, #{code := attempt_limit_reached}}, loom_control:resume(I2, context(), resume_command(snapshot(I2, Id)))),
            ok = loom_store:put(NewStore, projects, P),
            C = resume_command(S), Parent = self(),
            [spawn(fun() -> Parent ! {resumed, loom_control:resume(I2, context(), C)} end) || _ <- lists:seq(1, 3)],
            Replies = [receive {resumed, R} -> R after 5000 -> error(resume_timeout) end || _ <- lists:seq(1, 3)],
            ?assertMatch([{ok, _}], lists:usort(Replies)),
            {Pid, Envelope} = worker(Id), ?assertEqual(2, maps:get(generation, Envelope)),
            Pid ! finish, After = await_status(I2, Id, waiting_for_approval),
            ?assertEqual(2, maps:get(attempt_count, hd(maps:get(steps, After)))),
            stop(I2), loom_pg_test_instance:checkpoint(),
            {ok, I3} = loom_pg_test_instance:start_link(Restart), unlink(I3),
            try
                Again = await_status(I3, Id, suspended),
                ?assertMatch(#{count := 1, status := interrupted, attempts_used := 3}, maps:get(continuation, Again)),
                ?assertEqual(hd(Replies), loom_control:resume(I3, context(), C)),
                receive {operation_started, Id, _, _} -> error(automatic_resume) after 30 -> ok end
            after stop(I3) end
        after stop(I2) end
    end)
end) end}.

resume_command(S) -> #{schema_version => 1, command_id => <<"resume-command">>,
    workflow_id => maps:get(workflow_id, S), expected_revision => maps:get(revision, S)}.

reconciliation_test_() -> {timeout, 30, fun() ->
    Check = fun(I, _) ->
        {Id, Command} = suspended_attempt(I, <<"inspect">>, #{}),
        {ok, Receipt} = loom_control:reconcile(I, context(), Command),
        Evidence = await_inspection(I, Id, Command, checked),
        ?assertEqual(completed, maps:get(status, Evidence)),
        ?assertEqual(#{<<"verified">> => true}, maps:get(output, Evidence)),
        ?assertEqual({ok, Receipt}, loom_control:reconcile(I, context(), Command)),
        ?assertMatch({error, #{code := idempotency_conflict}},
            loom_control:reconcile(I, context(), Command#{attempt_id => <<"other">>})),
        ?assertEqual(suspended, maps:get(status, snapshot(I, Id))),
        ?assertEqual(1, maps:get(attempt_count, hd(maps:get(steps, snapshot(I, Id))))),
        ?assertNot(maps:is_key(receipt_ref, Evidence)),
        Events = all_events(I, Id, 0, []),
        ?assertEqual(1, length([E || E <- Events, maps:get(type, E) =:= <<"operation_reconciled">>])),
        receive {operation_started, Id, _, _} -> error(replayed_operation) after 30 -> ok end
    end,
    with_instance(Check),
    with_postgres(fun() -> with_instance(#{storage => postgres_test}, Check) end)
end}.

inspection_outcomes_test_() -> {timeout, 30, fun() -> with_instance(fun(I, Policy) ->
    lists:foreach(fun(Outcome) ->
        {Id, C} = suspended_attempt(I, atom_to_binary(Outcome), #{<<"inspect_outcome">> => atom_to_binary(Outcome)}),
        {ok, _} = loom_control:reconcile(I, context(), C),
        Evidence = await_inspection(I, Id, C, checked),
        ?assertEqual(Outcome, maps:get(outcome, maps:get(reconciliation, Evidence))),
        Expected = case Outcome of failed -> failed; cancelled -> cancelled; _ -> uncertain end,
        ?assertEqual(Expected, maps:get(status, Evidence)),
        ?assertEqual(suspended, maps:get(status, snapshot(I, Id)))
    end, [running, uncertain, safely_retryable, failed, cancelled]),
    lists:foreach(fun(Mode) ->
        {Id, C} = suspended_attempt(I, Mode, #{<<"inspect_mode">> => Mode}),
        {ok, _} = loom_control:reconcile(I, context(), C),
        Evidence = await_inspection(I, Id, C, failed),
        ?assertEqual(uncertain, maps:get(status, Evidence))
    end, [<<"exception">>, <<"wrong_generation">>, <<"oversized">>, <<"missing_receipt">>, <<"forged_receipt">>]),
    {Id, C} = suspended_attempt(I, <<"authority-check">>, #{<<"inspect_mode">> => <<"blocked">>}),
    Wrong = (context())#{scope => (maps:get(scope, context()))#{tenant => <<"wrong">>}},
    ?assertMatch({error, #{code := not_found}}, loom_control:reconcile(I, Wrong, C)),
    ?assertMatch({error, #{code := stale_revision}}, loom_control:reconcile(I, context(), C#{expected_revision => 0})),
    ?assertMatch({error, #{code := attempt_not_reconcilable}}, loom_control:reconcile(I, context(), C#{step_id => <<"review">>})),
    ets:insert(Policy, {reconcile, deny}),
    ?assertMatch({error, #{code := forbidden}}, loom_control:reconcile(I, context(), C)),
    ets:delete(Policy, reconcile),
    {ok, _} = loom_control:reconcile(I, context(), C),
    Inspector = inspection_worker(Id),
    Current = snapshot(I, Id),
    ?assertMatch({error, #{code := reconciliation_in_progress}}, loom_control:reconcile(I, context(),
        C#{command_id => <<"second">>, expected_revision => maps:get(revision, Current)})),
    ets:insert(Policy, {reconcile_complete, deny}), Inspector ! finish,
    Evidence = await_inspection(I, Id, C, failed),
    ?assertEqual(forbidden, maps:get(error, maps:get(reconciliation, Evidence))),
    ?assertEqual(uncertain, maps:get(status, Evidence))
end) end}.

inspection_restart_test_() -> {timeout, 30, fun() -> with_postgres(fun() ->
    with_instance(#{storage => postgres_test}, fun(I, _) ->
        {Id, C} = suspended_attempt(I, <<"restart-inspection">>, #{<<"inspect_mode">> => <<"blocked">>}),
        {ok, Receipt} = loom_control:reconcile(I, context(), C),
        Inspector = inspection_worker(Id), Options = loom_instance:options(I),
        stop(I),
        ?assertNot(is_process_alive(Inspector)),
        Restart = (maps:with([operations, authorization], Options))#{id => maps:get(instance_id, Options), storage => postgres_test},
        {ok, I2} = loom_pg_test_instance:start_link(Restart), unlink(I2),
        try
            E = await_inspection(I2, Id, C, interrupted),
            ?assertEqual(uncertain, maps:get(status, E)),
            ?assertEqual({ok, Receipt}, loom_control:reconcile(I2, context(), C)),
            receive {inspection_started, Id, _, _} -> error(replayed_inspection) after 50 -> ok end,
            NewC = C#{command_id => <<"explicit-new-check">>, expected_revision => maps:get(revision, snapshot(I2, Id))},
            {ok, NewReceipt} = loom_control:reconcile(I2, context(), NewC),
            NewInspector = inspection_worker(Id), NewInspector ! finish,
            _ = await_inspection(I2, Id, NewC, checked),
            stop(I2),
            {ok, I3} = loom_pg_test_instance:start_link(Restart), unlink(I3),
            try
                Settled = await_inspection(I3, Id, NewC, checked),
                ?assertEqual(completed, maps:get(status, Settled)),
                ?assertEqual({ok, NewReceipt}, loom_control:reconcile(I3, context(), NewC)),
                ?assertEqual(suspended, maps:get(status, snapshot(I3, Id)))
            after stop(I3) end
        after stop(I2) end
    end)
end) end}.

inspection_timeout_test_() -> {timeout, 15, fun() -> with_instance(fun(I, _) ->
    {Id, C} = suspended_attempt(I, <<"inspection-timeout">>, #{<<"inspect_mode">> => <<"blocked">>}),
    {ok, _} = loom_control:reconcile(I, context(), C),
    Inspector = inspection_worker(Id),
    timer:sleep(5050),
    E = await_inspection(I, Id, C, failed),
    ?assertEqual(inspection_timeout, maps:get(error, maps:get(reconciliation, E))),
    ?assertNot(is_process_alive(Inspector))
end) end}.

suspended_attempt(I, Name, Input) ->
    {ok, #{workflow_id := Id}} = loom_control:submit(I, context(), submission(Name, Input#{<<"mode">> => <<"uncertain">>})),
    S = await_status(I, Id, suspended), [Step | _] = maps:get(steps, S), [Attempt] = maps:get(attempts, Step),
    {Id, #{schema_version => 1, command_id => <<"inspect-command">>, workflow_id => Id,
        expected_revision => maps:get(revision, S), step_id => maps:get(id, Step), attempt_id => maps:get(attempt_id, Attempt)}}.
await_inspection(I, Id, C, Status) -> await(fun() ->
    {ok, E} = loom_query:attempt(I, context(), #{schema_version => 1, workflow_id => Id,
        step_id => maps:get(step_id, C), attempt_id => maps:get(attempt_id, C)}),
    case maps:get(status, maps:get(reconciliation, E)) of Status -> {ok, E}; _ -> false end
end).
inspection_worker(Id) -> receive {inspection_started, Id, Pid, _} -> Pid after 5000 -> error(inspector_timeout) end.

inspect(Envelope, #{test_pid := TestPid} = Options) ->
    TestPid ! {inspection_started, maps:get(workflow_id, Envelope), self(), Envelope},
    Input = maps:get(<<"workflow">>, maps:get(input, Envelope)),
    Mode = maps:get(<<"inspect_mode">>, Input, <<>>),
    SuppliedUsage = case Mode of
        <<"blocked">> -> receive finish -> undefined; {finish_with_usage, N} -> N end;
        <<"exception">> -> error(private_exception);
        _ -> undefined
    end,
    Outcome = binary_to_existing_atom(maps:get(<<"inspect_outcome">>, Input, <<"completed">>)),
    R0 = (maps:with([schema_version, instance_id, scope, workflow_id, task_id, attempt_id,
        operation_id, generation, input_digest], Envelope))#{outcome => Outcome,
            output => #{<<"verified">> => true}, receipt_ref => <<"verified-inspection">>},
    WithUsage = case SuppliedUsage of undefined -> fixture_usage(Envelope, R0, <<"inspect_usage">>); _ -> R0#{usage_microunits => SuppliedUsage} end,
    R = case maps:get(<<"remote">>, Input, false) of
        true -> TestPid ! {remote_inspection, maps:get(workflow_id, Envelope), Options}, WithUsage#{remote_ref => <<"private-remote-id">>};
        false -> WithUsage
    end,
    case Mode of
        <<"wrong_remote_ref">> -> R#{remote_ref => <<"different-remote-id">>};
        <<"wrong_generation">> -> R#{generation => 999};
        <<"oversized">> -> R#{output => binary:copy(<<"x">>, 5000)};
        <<"missing_receipt">> -> maps:remove(receipt_ref, R);
        <<"forged_receipt">> -> R#{receipt_ref => <<"forged">>};
        _ -> R
    end.

stale_cancel_during_completion_test_() -> {timeout, 30, fun() ->
    Check = fun(I, Policy) ->
        {ok, #{workflow_id := Id}} = loom_control:submit(I, context(),
            submission(<<"cancel-race">>, #{<<"mode">> => <<"delayed">>})),
        {Worker, Envelope} = worker(Id),
        S = await_step(I, Id, <<"draft">>, running),
        ets:insert(Policy, {cancel, {pause, self()}}),
        Command = #{schema_version => 1, command_id => <<"stale-cancel">>, workflow_id => Id,
            expected_revision => maps:get(revision, S), reason => <<"race">>},
        Parent = self(), Ref = make_ref(),
        spawn(fun() -> Parent ! {Ref, loom_control:cancel(I, context(), Command)} end),
        Coordinator = receive {authorization_waiting, Owner} -> Owner after 5000 -> error(auth_timeout) end,
        Worker ! finish,
        Store = loom_services:store(loom_instance:options(I)),
        await(fun() -> case loom_store:get(Store, tasks, maps:get(task_id, Envelope)) of
            {ok, #task{status = completed}} -> {ok, true}; _ -> false end end),
        Coordinator ! continue_authorization,
        receive {Ref, Result} -> ?assertMatch({error, #{code := stale_revision}}, Result)
        after 5000 -> error(cancel_timeout) end,
        ?assert(is_process_alive(Coordinator)),
        _ = await_status(I, Id, waiting_for_approval),
        {ok, P} = loom_store:get(Store, projects, Id),
        ?assertEqual(#{}, maps:get(commands, loom_workflow:metadata(P)))
    end,
    with_instance(Check),
    with_postgres(fun() -> with_instance(#{storage => postgres_test}, Check) end)
end}.

parallel_admission_test_() -> {timeout, 30, fun() ->
    lists:foreach(fun(Storage) ->
        Check = fun() -> with_instance(#{storage => Storage}, fun(I, _) ->
            D = definition(), [First, _, Gate] = maps:get(steps, D),
            Parallel = D#{steps => [First#{id => <<"a">>}, First#{id => <<"b">>},
                Gate#{dependencies => [<<"a">>, <<"b">>]}]},
            Cmd = (submission(<<"parallel">>, #{}))#{definition => Parallel},
            {ok, #{workflow_id := Id}} = loom_control:submit(I, context(), Cmd),
            S = await_status(I, Id, waiting_for_approval),
            ?assertEqual([completed, completed, waiting_gate], [maps:get(status, Step) || Step <- maps:get(steps, S)]),
            Events = all_events(I, Id, 0, []),
            ?assertEqual(lists:seq(1, length(Events)), [maps:get(sequence, E) || E <- Events])
        end) end,
        case Storage of ets -> Check(); postgres_test -> with_postgres(Check) end
    end, [ets, postgres_test])
end}.

racing_decisions_test_() -> {timeout, 30, fun() ->
    with_instance(fun racing_decisions/2),
    with_postgres(fun() -> with_instance(#{storage => postgres_test}, fun racing_decisions/2) end)
end}.

racing_decisions(I, _) ->
    {ok, #{workflow_id := Id}} = loom_control:submit(I, context(), submission(<<"racing-decisions">>, #{})),
    S = await_status(I, Id, waiting_for_approval),
    Gate = lists:last(maps:get(steps, S)),
    Approve = (decision(S, Gate, approve))#{command_id => <<"approve">>},
    Reject = (decision(S, Gate, reject))#{command_id => <<"reject">>},
    Parent = self(), Ref = make_ref(),
    [spawn(fun() -> Parent ! {Ref, C, loom_control:decide_gate(I, context(), C)} end) || C <- [Approve, Reject]],
    Results = [receive {Ref, C, R} -> {C, R} after 5000 -> error(decision_timeout) end || _ <- [1, 2]],
    [{Winner, {ok, Receipt}}] = [{C, R} || {C, R = {ok, _}} <- Results],
    ?assertEqual(1, length([E || {_, {error, E}} <- Results])),
    Status = case maps:get(decision, Winner) of approve -> completed; reject -> rejected end,
    _ = await_status(I, Id, Status),
    ?assertEqual({ok, Receipt}, loom_control:decide_gate(I, context(), Winner)),
    Store = loom_services:store(loom_instance:options(I)),
    {ok, Project} = loom_store:get(Store, projects, Id),
    ?assertEqual(1, map_size(maps:get(commands, loom_workflow:metadata(Project)))),
    {ok, GateTask} = loom_store:get(Store, tasks, maps:get(task_id, Gate)),
    ?assertEqual(Status, GateTask#task.status),
    Events = [E || E <- loom_store:list_events(Store, Id), E#event.type =:= workflow_gate_decided],
    ?assertEqual(1, length(Events)).

workflow_test_() -> {timeout, 30, fun() -> with_instance(fun(I, _) ->
    C = context(), Command = submission(<<"one">>, #{}),
    {ok, Reply = #{workflow_id := Id}} = loom_control:submit(I, C, Command),
    ?assertEqual({ok, Reply}, loom_control:submit(I, C, Command)),
    ?assertMatch({error, #{code := idempotency_conflict}}, loom_control:submit(I, C, Command#{input => #{<<"new">> => true}})),
    Snapshot = await_status(I, Id, waiting_for_approval),
    [Draft, Review, Gate] = maps:get(steps, Snapshot),
    ?assertEqual(#{<<"draft">> => <<"draft-v1">>}, maps:get(output, Draft)),
    ?assertEqual(#{<<"approved">> => true, <<"candidate">> => maps:get(output, Draft)}, maps:get(output, Review)),
    GateCommand = decision(Snapshot, Gate, approve),
    ?assertMatch({error, #{code := stale_revision}}, loom_control:decide_gate(I, C, GateCommand#{expected_revision => 0})),
    ?assertMatch({error, #{code := stale_gate}}, loom_control:decide_gate(I, C, GateCommand#{policy_version => <<"old">>})),
    ?assertMatch({error, #{code := forbidden}}, loom_control:decide_gate(I, C, GateCommand#{receipt_ref => <<"invented">>})),
    {ok, Receipt} = loom_control:decide_gate(I, C, GateCommand),
    _ = await_status(I, Id, completed),
    ?assertEqual({ok, Receipt}, loom_control:decide_gate(I, C, GateCommand)),
    ?assertMatch({error, #{code := idempotency_conflict}}, loom_control:decide_gate(I, C, GateCommand#{decision => reject})),
    {ok, Page} = loom_query:events(I, C, #{schema_version => 1, workflow_id => Id, after_sequence => 0, limit => 2}),
    ?assertEqual(true, maps:get(has_more, Page)),
    Events = all_events(I, Id, 0, []),
    ?assertEqual(lists:seq(1, length(Events)), [maps:get(sequence, E) || E <- Events]),
    lists:foreach(fun(E) -> ?assertMatch({ok, _}, loom_protocol:validate(event, E)) end, Events),
    ?assertEqual(workflow_submitted, binary_to_existing_atom(maps:get(type, hd(Events)))),
    [DecisionEvent] = [E || E <- Events, maps:get(type, E) =:= <<"workflow_gate_decided">>],
    Audit = maps:get(data, DecisionEvent),
    ?assertEqual(<<"host-user">>, maps:get(<<"actor_id">>, Audit)),
    ?assertEqual(maps:get(expected_revision, GateCommand), maps:get(<<"expected_revision">>, Audit)),
    ?assertEqual(maps:get(candidate_digest, GateCommand), maps:get(<<"candidate_digest">>, Audit)),
    ?assertEqual(<<"host-receipt">>, maps:get(<<"receipt_ref">>, Audit)),
    ?assertNot(maps:is_key(<<"authority_ref">>, Audit)),
    ?assert(is_binary(iolist_to_binary(json:encode(snapshot(I, Id))))),
    {ok, Sup} = loom_project_sup_sup:project_pid(loom_instance:service(I, loom_project_sup_sup), Id),
    Children = [Name || {Name, _, _, _} <- supervisor:which_children(Sup)],
    ?assertEqual(lists:sort([loom_task_sup, loom_worker_sup, loom_job_sup, loom_scheduler, loom_project_coordinator]), lists:sort(Children)),
    Store = loom_services:store(loom_instance:dependencies(I)),
    ?assertEqual([completed, completed], [E#execution.status || E <- loom_store:list(Store, executions)]),
    ?assertEqual(false, lists:member(loom_repo_manager, Children))
end) end}.

isolation_cancel_test_() -> {timeout, 30, fun() -> with_instance(fun(A, _) -> with_instance(fun(B, _) ->
    Cmd = submission(<<"same">>, #{<<"mode">> => <<"delayed">>}),
    {ok, #{workflow_id := IdA}} = loom_control:submit(A, context(), Cmd),
    {WA, _} = worker(IdA),
    {ok, #{workflow_id := IdB}} = loom_control:submit(B, context(), Cmd),
    {WB, _} = worker(IdB),
    ?assertNotEqual(IdA, IdB),
    Wrong = (context())#{scope => (maps:get(scope, context()))#{tenant => <<"other">>}},
    ?assertMatch({error, #{code := not_found}}, loom_query:get(A, Wrong, query(IdA))),
    ?assertMatch({error, #{code := not_found}}, loom_query:get(B, context(), query(IdA))),
    {ok, #{workflow_id := Id2}} = loom_control:submit(A, context(), submission(<<"two">>, #{})),
    _ = await_status(A, Id2, waiting_for_approval),
    S = await_step(A, IdA, <<"draft">>, running),
    Cancel = #{schema_version => 1, command_id => <<"cancel">>, workflow_id => IdA,
        expected_revision => maps:get(revision, S), reason => <<"operator request">>},
    {ok, Receipt} = loom_control:cancel(A, context(), Cancel),
    _ = await_status(A, IdA, cancelled),
    ?assertNot(is_process_alive(WA)),
    ?assert(is_process_alive(WB)),
    ?assertEqual({ok, Receipt}, loom_control:cancel(A, context(), Cancel)),
    WB ! finish,
    _ = await_status(B, IdB, waiting_for_approval),
    {ok, List} = loom_query:list(A, context(), #{schema_version => 1, after_id => <<>>, limit => 1}),
    ?assertEqual(1, length(maps:get(workflows, List))),
    ?assertEqual(true, maps:get(has_more, List)),
    {ok, Empty} = loom_query:list(A, Wrong, #{schema_version => 1, after_id => <<>>, limit => 10}),
    ?assertEqual([], maps:get(workflows, Empty))
end) end) end}.

result_outcomes_test_() -> {timeout, 30, fun() -> with_instance(fun(I, _) ->
    lists:foreach(fun({Mode, Expected}) ->
        {ok, #{workflow_id := Id}} = loom_control:submit(I, context(), submission(Mode, #{<<"mode">> => Mode})),
        _ = await_status(I, Id, Expected)
    end, [{<<"failed">>, failed}, {<<"uncertain">>, suspended}, {<<"running">>, suspended},
          {<<"invalid_identity">>, failed}, {<<"oversized">>, failed}]),
    {ok, #{workflow_id := Rejected}} = loom_control:submit(I, context(), submission(<<"rejected">>, #{})),
    S = await_status(I, Rejected, waiting_for_approval),
    {ok, _} = loom_control:decide_gate(I, context(), decision(S, lists:last(maps:get(steps, S)), reject)),
    _ = await_status(I, Rejected, rejected)
end) end}.

authority_test_() -> {timeout, 30, fun() -> with_instance(fun(I, Policy) ->
    C = context(), Command = submission(<<"authority">>, #{<<"mode">> => <<"delayed">>}),
    Denied = C#{actor => #{id => <<"caller">>, authority_ref => <<"forged">>}},
    ?assertMatch({error, #{code := forbidden}}, loom_control:submit(I, Denied, Command)),
    D = maps:get(definition, Command), [First | Rest] = maps:get(steps, D),
    Unknown = Command#{definition => D#{steps => [First#{operation => <<"unknown">>} | Rest]}},
    ?assertMatch({error, _}, loom_control:submit(I, C, Unknown)),
    {ok, #{workflow_id := Id}} = loom_control:submit(I, C, Command),
    {W, Envelope} = worker(Id),
    ?assertMatch({ok, _}, loom_protocol:validate(operation, Envelope)),
    {ok, Digest} = loom_protocol:digest(payload, #{schema_version => 1, value => maps:get(input, Envelope)}),
    ?assertEqual(Digest, maps:get(input_digest, Envelope)),
    true = ets:insert(Policy, {complete, deny}),
    W ! finish,
    _ = await_status(I, Id, failed),
    true = ets:insert(Policy, {read, deny}),
    ?assertMatch({error, #{code := forbidden}}, loom_query:get(I, C, query(Id))),
    ?assertMatch({error, #{code := forbidden}}, loom_query:events(I, C, #{schema_version => 1, workflow_id => Id, after_sequence => 0, limit => 1})),
    {ok, Empty} = loom_query:list(I, C, #{schema_version => 1, after_id => <<>>, limit => 10}),
    ?assertEqual([], maps:get(workflows, Empty))
end) end}.

default_deny_test() ->
    {ok, I} = loom_pg_test_instance:start_link(#{id => unique_id(), storage => ets}), unlink(I),
    try ?assertMatch({error, #{code := forbidden}}, loom_control:submit(I, context(),
        (submission(<<"deny">>, #{}))#{definition => (definition())#{steps => [#{id => <<"gate">>, kind => gate, dependencies => [], policy => <<"host">>}]}}))
    after stop(I) end,
    ?assertEqual({error, invalid_instance_options}, loom_pg_test_instance:start_link(#{id => unique_id(), operations =>
        #{{<<"mutation">>, <<"1">>} => #{module => ?MODULE, options => #{}, effect => unclassified}}})).

deadline_test_() -> {timeout, 15, fun() -> with_instance(fun(I, _) ->
    D = definition(), Limits = maps:get(limits, D),
    Command = (submission(<<"deadline">>, #{<<"mode">> => <<"delayed">>}))#{definition => D#{limits => Limits#{max_duration_ms => 300}}},
    {ok, #{workflow_id := Id}} = loom_control:submit(I, context(), Command),
    {W, _} = worker(Id),
    _ = await_status(I, Id, failed),
    ?assertNot(is_process_alive(W))
end) end}.

restart_test_() -> {timeout, 30, fun() -> with_instance(fun(I, _) ->
    {ok, #{workflow_id := Id}} = loom_control:submit(I, context(), submission(<<"restart">>, #{<<"mode">> => <<"delayed">>})),
    {W, _} = worker(Id),
    Context = loom_instance:service(I, loom_capacity_manager), exit(Context, kill),
    _ = await_status(I, Id, suspended),
    ?assertNot(is_process_alive(W)),
    {ok, #{aggregate := #{execution := Execution}}} = loom_query:list(I, context(),
        #{schema_version => 1, after_id => <<>>, limit => 1, include_execution => true}),
    ?assertMatch(#{local := #{active := 0, queued := 0}, outstanding_reservations := #{status := available}}, Execution),
    [Draft | _] = maps:get(operations, Execution),
    ?assertMatch(#{by_status := #{uncertain := 1}}, Draft),
    receive {operation_started, Id, _, _} -> error(replayed_interrupted_operation) after 100 -> ok end
end) end}.

effects_test_() -> {timeout, 30, fun() ->
    lists:foreach(fun(Effect) ->
        Entry = #{module => ?MODULE, options => #{test_pid => self()}, effect => Effect},
        with_instance(#{operations => #{{<<"fixture.draft">>, <<"1">>} => Entry,
            {<<"fixture.review">>, <<"1">>} => Entry}}, fun(I, Policy) ->
            %% Invalid/cross-attempt results after invocation are ambiguous effects.
            lists:foreach(fun(Mode) ->
                {ok, #{workflow_id := Id}} = loom_control:submit(I, context(), submission(Mode, #{<<"mode">> => Mode})),
                _ = await_status(I, Id, suspended)
            end, [<<"invalid_identity">>, <<"oversized">>, <<"exception">>, <<"forged_receipt">>]),
            {ok, #{workflow_id := Good}} = loom_control:submit(I, context(), submission(<<"effect-ok">>, #{})),
            _ = await_status(I, Good, waiting_for_approval),
            {ok, #{workflow_id := Revoked}} = loom_control:submit(I, context(), submission(<<"effect-revoked">>, #{<<"mode">> => <<"delayed">>})),
            {Worker, Envelope} = worker(Revoked),
            ?assertEqual(Effect, maps:get(effect, Envelope)),
            Store = loom_services:store(loom_instance:dependencies(I)),
            {ok, Intent} = loom_store:get(Store, executions, maps:get(attempt_id, Envelope)),
            ?assertEqual(Envelope, maps:get(intent, Intent#execution.result)),
            ets:insert(Policy, {complete, deny}), Worker ! finish,
            _ = await_status(I, Revoked, suspended), ets:delete(Policy, complete),
            {ok, #{workflow_id := Cancelled}} = loom_control:submit(I, context(), submission(<<"effect-cancel">>, #{<<"mode">> => <<"delayed">>})),
            {CancelledWorker, _} = worker(Cancelled),
            S = await_step(I, Cancelled, <<"draft">>, running),
            {ok, _} = loom_control:cancel(I, context(), #{schema_version => 1, command_id => <<"stop">>, workflow_id => Cancelled,
                expected_revision => maps:get(revision, S), reason => <<"stop">>}),
            _ = await_status(I, Cancelled, suspended),
            ?assertNot(is_process_alive(CancelledWorker))
        end)
    end, [billable, idempotent_mutation, uncertain_mutation])
end}.

queued_effect_cancel_test_() -> {timeout, 15, fun() ->
    Entry = #{module => ?MODULE, options => #{test_pid => self()}, effect => uncertain_mutation},
    with_instance(#{capacity => #{max_workers => 1}, operations => #{
        {<<"fixture.draft">>, <<"1">>} => Entry, {<<"fixture.review">>, <<"1">>} => Entry}}, fun(I, _) ->
        {ok, #{workflow_id := Running}} = loom_control:submit(I, context(), submission(<<"slot-owner">>, #{<<"mode">> => <<"delayed">>})),
        {Worker, _} = worker(Running),
        {ok, #{workflow_id := Queued}} = loom_control:submit(I, context(), submission(<<"queued">>, #{<<"mode">> => <<"delayed">>})),
        Store = loom_services:store(loom_instance:dependencies(I)),
        await(fun() -> case loom_store:list_by(Store, executions, fun(E) ->
            E#execution.project_id =:= Queued andalso E#execution.status =:= queued end) of
                [_] -> {ok, true}; _ -> false end end),
        Snapshot = await_step(I, Queued, <<"draft">>, ready),
        {ok, _} = loom_control:cancel(I, context(), #{schema_version => 1, command_id => <<"cancel-queued">>,
            workflow_id => Queued, expected_revision => maps:get(revision, Snapshot), reason => <<"cancel queued">>}),
        _ = await_status(I, Queued, cancelled),
        ?assert(is_process_alive(Worker)),
        receive {operation_started, Queued, _, _} -> error(queued_effect_invoked) after 50 -> ok end,
        Worker ! finish,
        _ = await_status(I, Running, waiting_for_approval)
    end)
end}.

capacity_denial_test_() -> {timeout, 15, fun() ->
    with_instance(#{capacity => #{global_budget => 0}}, fun(I, _) ->
        {ok, #{workflow_id := Id}} = loom_control:submit(I, context(), submission(<<"denied">>, #{})),
        _ = await_status(I, Id, failed)
    end)
end}.

concurrent_submission_test_() -> {timeout, 15, fun() -> with_instance(fun(I, _) ->
    Parent = self(), C = context(), Cmd = submission(<<"concurrent">>, #{}),
    [spawn(fun() -> Parent ! {submitted, loom_control:submit(I, C, Cmd)} end) || _ <- lists:seq(1, 10)],
    Replies = [receive {submitted, R} -> R after 5000 -> error(submit_timeout) end || _ <- lists:seq(1, 10)],
    ?assertMatch([{ok, #{workflow_id := _}}], lists:usort(Replies)),
    [{ok, #{workflow_id := Id}} | _] = Replies,
    _ = await_status(I, Id, waiting_for_approval),
    Store = loom_services:store(loom_instance:dependencies(I)),
    ?assertEqual(2, length(loom_store:list(Store, executions)))
end) end}.

aggregate_input_limit_test_() -> {timeout, 15, fun() -> with_instance(fun(I, _) ->
    D = definition(), Limits = maps:get(limits, D), [Draft, Review, Gate] = maps:get(steps, D),
    Fork = Draft#{id => <<"draft2">>},
    Base = D#{limits => Limits#{max_output_bytes => 800000}},
    %% Each result is valid separately. Binding both into one operation or gate
    %% would exceed the native payload limit and must never invoke a worker.
    lists:foreach(fun({Name, Steps}) ->
        Cmd = (submission(Name, #{<<"mode">> => <<"large_valid">>}))#{definition => Base#{steps => Steps}},
        {ok, #{workflow_id := Id}} = loom_control:submit(I, context(), Cmd),
        _ = await_status(I, Id, failed)
    end, [{<<"large-operation">>, [Draft, Fork, Review#{dependencies => [<<"draft">>, <<"draft2">>]}, Gate]},
          {<<"large-gate">>, [Draft, Fork, Gate#{dependencies => [<<"draft">>, <<"draft2">>]}]}])
end) end}.

postgres_recovery_test_() -> {timeout, 30, fun() -> with_postgres(fun() ->
    with_instance(#{storage => postgres_test}, fun(I, _) ->
        Options = loom_instance:options(I),
        InstanceId = maps:get(instance_id, Options),
        Cmd = submission(<<"durable">>, #{<<"mode">> => <<"delayed">>}),
        {ok, #{workflow_id := Id}} = loom_control:submit(I, context(), Cmd),
        {W, Envelope} = worker(Id),
        stop(I), ?assertNot(is_process_alive(W)),
        ok = loom_pg_test_instance:checkpoint(),
        RestartOptions = (maps:with([operations, authorization], Options))#{id => InstanceId, storage => postgres_test},
        {ok, Restarted} = loom_pg_test_instance:start_link(RestartOptions), unlink(Restarted),
        try
            _ = await_status(Restarted, Id, suspended),
            {ok, Evidence} = loom_query:attempt(Restarted, context(), #{schema_version => 1,
                workflow_id => Id, step_id => <<"draft">>, attempt_id => maps:get(attempt_id, Envelope)}),
            ?assertEqual(maps:get(input, Envelope), maps:get(input, Evidence)),
            ?assertEqual(false, maps:get(output_available, Evidence)),
            ?assertEqual({ok, #{schema_version => 1, workflow_id => Id}}, loom_control:submit(Restarted, context(), Cmd)),
            receive {operation_started, Id, _, _} -> error(replayed_interrupted_operation) after 100 -> ok end,
            ?assert(lists:any(fun(E) -> maps:get(type, E) =:= <<"workflow_suspended">> end, all_events(Restarted, Id, 0, [])))
        after stop(Restarted) end
    end)
end) end}.
with_postgres(Fun) -> loom_pg_test_instance:with_postgres(Fun).

usage_cohort_test_() -> {timeout, 30, fun() -> each_history_store(1, fun(I, Policy) ->
    O = loom_instance:options(I), Store = loom_services:store(O), C = context(),
    Id = aggregate_fixture(O, C, <<"usage">>, 1000, failed, 20),
    Hidden = aggregate_fixture(O, C, <<"hidden">>, 1000, completed, 20),
    Old = aggregate_fixture(O, C, <<"old">>, 999, completed, 20),
    Other = C#{scope => (maps:get(scope, C))#{tenant => <<"other">>}},
    Foreign = aggregate_fixture(O, Other, <<"foreign">>, 1000, completed, 20),
    B = #{reason => admitted, reserved_microunits => 10, limit_microunits => 100, workflow_limit_microunits => 100},
    R = #{budget => B, capacity => #{reserved => true}, intent => #{}, budget_receipt => <<"private-receipt">>},
    Cases = [{completed, R#{budget_usage => 0}},
        {failed, R#{budget_usage => 20, budget_corrections => [#{usage_microunits => 5, receipt_ref => <<"fixture-correction">>}]}},
        {superseded, R#{budget_usage => 15}}, {cancelled, R},
        {queued, maps:remove(intent, R)}, {cancelled, maps:remove(intent, R)},
        {failed, R#{budget => B#{reason => instance_budget_exhausted}}}, {completed, #{}}],
    Attempts = [#execution{id = integer_to_binary(N), project_id = Id, status = State, result = Result}
        || {N, {State, Result}} <- lists:enumerate(Cases)],
    [ok = loom_store:put(Store, executions, E) || E <- Attempts ++ [
        #execution{id = H, project_id = H, status = completed, result = R#{budget_usage => 999}} || H <- [Hidden, Old, Foreign]]],
    ets:insert(Policy, {{deny_read, Hidden}, true}),
    Q = #{schema_version => 1, created_from_unix_ms => 1000, created_before_unix_ms => 1001,
        include_usage => true, attempt_scan_limit => 8},
    {ok, #{total := 1, usage := U}} = loom_query:aggregate(I, C, Q),
    ?assertMatch(#{status := available, total_attempts := 8, verified_count := 3, reserved_count := 2,
        unaccounted_count := 1, released_count := 1, denied_count := 1, overrun_count := 1,
        corrected_count := 1, correction_count := 1, verified_usage_microunits := 20,
        reserved_microunits := 20, complete := false, total_usage_microunits := null}, U),
    Encoded = iolist_to_binary(json:encode(U)),
    ?assertEqual(nomatch, binary:match(Encoded, <<"private-receipt">>)),
    ?assertEqual(nomatch, binary:match(Encoded, Id)),
    ?assertMatch({ok, #{workflows := [], aggregate := #{usage := #{verified_usage_microunits := 20}}}},
        loom_query:list(I, C, Q#{after_id => <<"zz">>, limit => 1})),
    ?assertMatch({ok, #{usage := #{total_attempts := 0, complete := true, total_usage_microunits := 0,
        verified_usage_microunits := null}}}, loom_query:aggregate(I, C, Q#{search => <<"missing">>})),
    ?assertMatch({ok, #{usage := #{total_attempts := 0}}}, loom_query:aggregate(I, C, Q#{status => completed})),
    ?assertMatch({ok, #{usage := #{total_usage_microunits := 999}}}, loom_query:aggregate(I, Other, Q)),
    ?assertMatch({ok, #{total := 1, usage := #{status := query_limit_exceeded}}},
        loom_query:aggregate(I, C, Q#{attempt_scan_limit => 7})),
    {ok, Without} = loom_query:aggregate(I, C, maps:remove(include_usage, Q)),
    ?assertNot(maps:is_key(usage, Without)),
    %% Late settlement of a cancelled attempt, then an absolute corrected charge.
    Fourth = lists:nth(4, Attempts),
    ok = loom_store:put(Store, executions, Fourth#execution{result = R#{budget_usage => 7}}),
    ?assertMatch({ok, #{usage := #{verified_usage_microunits := 27, reserved_microunits := 10}}},
        loom_query:aggregate(I, C, Q)),
    Huge = (hd(Attempts))#execution{result = R#{budget_usage => 9007199254740991}},
    ok = loom_store:put(Store, executions, Huge),
    ?assertMatch({ok, #{usage := #{status := amount_limit_exceeded}}}, loom_query:aggregate(I, C, Q)),
    ets:insert(Policy, {read, deny}),
    ?assertMatch({ok, #{usage := #{total_attempts := 0}}}, loom_query:aggregate(I, C, Q)),
    ets:insert(Policy, {list, deny}),
    ?assertMatch({error, #{code := forbidden}}, loom_query:aggregate(I, C, Q))
end) end}.

usage_ownership_race_test_() -> {timeout, 30, fun() -> each_history_store(1, fun(I, Policy) ->
    O = loom_instance:options(I), Store = loom_services:store(O), C = context(),
    Id = aggregate_fixture(O, C, <<"usage-race">>, 1000, completed, 20),
    {ok, P} = loom_store:get(Store, projects, Id), W = loom_workflow:metadata(P),
    ets:insert(Policy, {read, {pause, self()}}), Parent = self(),
    spawn(fun() -> Parent ! {usage_page, loom_query:list(I, C,
        #{schema_version => 1, after_id => <<>>, limit => 1, include_usage => true})} end),
    Reader = receive {authorization_waiting, R} -> R after 5000 -> error(no_usage_reader) end,
    Other = C#{scope => (maps:get(scope, C))#{tenant => <<"other">>}},
    ok = loom_store:put(Store, projects, P#project{planning_context = #{workflow => W#{context => Other}}}),
    Reader ! continue_authorization,
    receive {usage_page, Result} ->
        ?assertMatch({ok, #{aggregate := #{usage := #{status := cohort_changed}}}}, Result)
        after 5000 -> error(usage_timeout) end
end) end}.

usage_snapshot_race_test_() -> {timeout, 30, fun() -> each_history_store(1, fun(I, _) ->
    O = loom_instance:options(I), Store = loom_services:store(O),
    Id = aggregate_fixture(O, context(), <<"usage-snapshot">>, 1000, completed, 20),
    R = #{budget => #{reason => admitted, reserved_microunits => 10, limit_microunits => 100,
        workflow_limit_microunits => 100}, budget_usage => 0},
    A = #execution{id = <<"a">>, project_id = Id, status = completed, result = R},
    B = A#execution{id = <<"b">>},
    ok = loom_store:transaction(Store, fun() ->
        loom_store:put(Store, executions, A), loom_store:put(Store, executions, B)
    end),
    Parent = self(), Writer = spawn_link(fun() ->
        receive start -> ok end,
        lists:foreach(fun(N) ->
            Next = R#{budget_usage => N rem 2},
            loom_store:transaction(Store, fun() ->
                loom_store:put(Store, executions, A#execution{result = Next}),
                loom_store:put(Store, executions, B#execution{result = Next})
            end)
        end, lists:seq(1, 40)), Parent ! usage_writer_done
    end), Writer ! start,
    lists:foreach(fun(_) ->
        {ok, #{aggregate := #{usage := U}}} = loom_query:list(I, context(),
            #{schema_version => 1, after_id => <<>>, limit => 1, include_usage => true}),
        ?assert(lists:member(maps:get(total_usage_microunits, U), [0, 2])),
        ?assertEqual(true, maps:get(complete, U))
    end, lists:seq(1, 40)),
    receive usage_writer_done -> ok after 5000 -> error(usage_writer_timeout) end,
    _ = catch loom_store:transaction(Store, fun() ->
        loom_store:put(Store, executions, A#execution{result = R#{budget_usage => 99}}), error(rollback_usage)
    end),
    {ok, #{aggregate := #{usage := #{total_usage_microunits := 0}}}} = loom_query:list(I, context(),
        #{schema_version => 1, after_id => <<>>, limit => 1, include_usage => true})
end) end}.

reservation_cohort_test_() -> {timeout, 30, fun() ->
    Check = fun(I, Policy) ->
        O = loom_instance:options(I), Store = loom_services:store(O), C = context(),
        A = execution_fixture(I, C, <<"reservations">>, uncertain),
        Hidden = execution_fixture(I, C, <<"private">>, uncertain),
        Other = C#{scope => (maps:get(scope, C))#{tenant => <<"other">>}},
        Foreign = execution_fixture(I, Other, <<"foreign">>, uncertain),
        Cases = [{queued, #{capacity => #{reserved => true}}}, {running, #{}},
            {uncertain, #{intent => #{operation_id => <<"dispatched">>}}},
            {uncertain, #{capacity => #{reserved => true}}}, {uncertain, #{}},
            {queued, #{capacity => #{reserved => false, reason => budget_denied}}},
            {completed, #{capacity => #{reserved => true}}},
            {superseded, #{capacity => #{reserved => true}, intent => #{}}}, {cancelled, #{}}],
        Attempts = [#execution{id = integer_to_binary(N), project_id = A, status = State, result = Result}
            || {N, {State, Result}} <- lists:enumerate(Cases)],
        [ok = loom_store:put(Store, executions, E) || E <- Attempts ++ [
            #execution{id = <<"hidden">>, project_id = Hidden}, #execution{id = <<"foreign">>, project_id = Foreign}]],
        ets:insert(Policy, {{deny_read, Hidden}, true}),
        Q = #{schema_version => 1, after_id => <<"zz">>, limit => 1, include_execution => true, attempt_scan_limit => 9,
            created_from_unix_ms => 1000, created_before_unix_ms => 1001},
        {ok, #{workflows := [], aggregate := #{total := 1, execution := X}}} = loom_query:list(I, C, Q),
        ?assertMatch(#{local := #{active := 0, queued := 0}, outstanding_reservations := #{status := available,
            held := 4, released := 4, denied := 1, total_attempts := 9, max_outstanding := 0, limit_kind := finite,
            held_by_state := #{queued := 1, running := 1, uncertain := 2}}}, X),
        %% Hidden attempts are not read or charged to this observation's budget.
        ?assertMatch({ok, #{aggregate := #{execution := #{outstanding_reservations := #{status := query_limit_exceeded}}}}},
            loom_query:list(I, C, Q#{attempt_scan_limit => 8})),
        ?assertMatch({ok, #{aggregate := #{execution := #{outstanding_reservations := #{held := 1, total_attempts := 1}}}}},
            loom_query:list(I, Other, Q#{attempt_scan_limit => 1})),
        ?assertMatch({ok, #{aggregate := #{execution := #{outstanding_reservations := #{held := 0, total_attempts := 0}}}}},
            loom_query:list(I, C, Q#{search => <<"no match">>, attempt_scan_limit => 1})),
        ets:insert(Policy, {observe_capacity, deny}),
        ?assertMatch({ok, #{aggregate := #{execution := #{outstanding_reservations := #{held := 4,
            max_outstanding := null, limit_kind := hidden}}}}}, loom_query:list(I, C, Q)),
        Settled = (lists:nth(3, Attempts))#execution{status = completed},
        ok = loom_store:put(Store, executions, Settled),
        ?assertMatch({ok, #{aggregate := #{execution := #{outstanding_reservations := #{held := 3, released := 5}}}}},
            loom_query:list(I, C, Q)),
        %% Rollback cannot publish an uncommitted release or index deletion.
        _ = catch loom_store:transaction(Store, fun() ->
            loom_store:put(Store, executions, (hd(Attempts))#execution{status = completed}),
            loom_store:delete(Store, executions, <<"2">>), error(rollback_reservations)
        end),
        ?assertMatch({ok, #{aggregate := #{execution := #{outstanding_reservations := #{held := 3, total_attempts := 9}}}}},
            loom_query:list(I, C, Q)),
        ets:insert(Policy, {read, deny}),
        ?assertMatch({ok, #{aggregate := #{execution := #{outstanding_reservations := #{held := 0, total_attempts := 0}}}}},
            loom_query:list(I, C, Q)),
        ets:insert(Policy, {list, deny}),
        ?assertMatch({error, #{code := forbidden}}, loom_query:list(I, C, Q))
    end,
    with_instance(#{capacity => #{max_outstanding => 0}}, Check),
    with_postgres(fun() -> with_instance(#{storage => postgres_test, capacity => #{max_outstanding => 0}}, Check) end)
end}.

reservation_snapshot_race_test_() -> {timeout, 30, fun() -> each_history_store(1, fun(I, _) ->
    O = loom_instance:options(I), Store = loom_services:store(O),
    Id = execution_fixture(I, context(), <<"reservation-snapshot">>, uncertain),
    A = #execution{id = <<"a">>, project_id = Id, status = running},
    B = #execution{id = <<"b">>, project_id = Id, status = running},
    ok = loom_store:transaction(Store, fun() ->
        loom_store:put(Store, executions, A), loom_store:put(Store, executions, B)
    end),
    Parent = self(), Writer = spawn_link(fun() ->
        receive start -> ok end,
        lists:foreach(fun(N) ->
            State = case N rem 2 of 0 -> running; _ -> completed end,
            loom_store:transaction(Store, fun() ->
                loom_store:put(Store, executions, A#execution{status = State}),
                loom_store:put(Store, executions, B#execution{status = State})
            end)
        end, lists:seq(1, 40)), Parent ! reservation_writer_done
    end), Writer ! start,
    lists:foreach(fun(_) ->
        {ok, #{aggregate := #{execution := #{outstanding_reservations := R}}}} = loom_query:list(I, context(),
            #{schema_version => 1, after_id => <<>>, limit => 1, include_execution => true}),
        ?assert(lists:member({maps:get(held, R), maps:get(released, R)}, [{0, 2}, {2, 0}]))
    end, lists:seq(1, 40)),
    receive reservation_writer_done -> ok after 5000 -> error(reservation_writer_timeout) end
end) end}.

reservation_ownership_race_test_() -> {timeout, 30, fun() -> each_history_store(1, fun(I, Policy) ->
    O = loom_instance:options(I), Store = loom_services:store(O), C = context(),
    Id = execution_fixture(I, C, <<"reservation-race">>, uncertain),
    ok = loom_store:put(Store, executions, #execution{id = <<"held">>, project_id = Id}),
    {ok, P} = loom_store:get(Store, projects, Id), W = loom_workflow:metadata(P),
    ets:insert(Policy, {observe_capacity, {pause, self()}}), Parent = self(),
    spawn(fun() -> Parent ! {reservation_page, loom_query:list(I, C,
        #{schema_version => 1, after_id => <<>>, limit => 1, include_execution => true})} end),
    Reader = receive {authorization_waiting, R} -> R after 5000 -> error(no_reservation_reader) end,
    Other = C#{scope => (maps:get(scope, C))#{tenant => <<"other">>}},
    ok = loom_store:put(Store, projects, P#project{planning_context = #{workflow => W#{context => Other}}}),
    Reader ! continue_authorization,
    receive {reservation_page, Result} ->
        ?assertMatch({ok, #{aggregate := #{execution := #{outstanding_reservations := #{status := cohort_changed}}}}}, Result)
        after 5000 -> error(reservation_timeout) end
end) end}.

execution_cohort_test_() -> {timeout, 30, fun() ->
    Check = fun(I, Policy) ->
        O = loom_instance:options(I), C = context(),
        A = execution_fixture(I, C, <<"visible-a">>, running),
        B = execution_fixture(I, C, <<"visible-b">>, ready),
        Hidden = execution_fixture(I, C, <<"hidden">>, uncertain),
        Other = C#{scope => (maps:get(scope, C))#{tenant => <<"other">>}},
        Foreign = execution_fixture(I, Other, <<"foreign">>, running),
        ets:insert(Policy, {{deny_read, Hidden}, true}),
        Manager = loom_instance:service(I, loom_capacity_manager),
        {granted, RA} = loom_capacity_manager:request(Manager, A, execution_task(O, A), <<"fixture-requester">>, normal, self()),
        {queued, RH} = loom_capacity_manager:request(Manager, Hidden, execution_task(O, Hidden), <<"fixture-requester">>, normal, self()),
        {queued, _} = loom_capacity_manager:request(Manager, B, execution_task(O, B), <<"fixture-requester">>, normal, self()),
        {queued, _} = loom_capacity_manager:request(Manager, Foreign, execution_task(O, Foreign), <<"fixture-requester">>, normal, self()),
        Q = #{schema_version => 1, created_from_unix_ms => 1000, created_before_unix_ms => 2000,
            include_execution => true, after_id => <<"zz">>, limit => 1},
        {ok, #{workflows := [], aggregate := #{total := 2, execution := X}}} = loom_query:list(I, C, Q),
        ?assertMatch(#{status := available, local := #{status := available, active := 1, queued := 1,
            max_workers := 1}, waiting_gates := 2, remote_health := unknown, outstanding_reservations := #{status := available}}, X),
        [Draft, Review] = maps:get(operations, X),
        ?assertMatch(#{operation := <<"fixture.draft">>, by_status := #{running := 1, ready := 1, uncertain := 0},
            active_local := 1, queued_local := 1}, Draft),
        ?assertMatch(#{by_status := #{waiting_dependencies := 2}}, Review),
        ?assertMatch({ok, #{aggregate := #{execution := #{local := #{active := 0, queued := 1}}}}},
            loom_query:list(I, C, Q#{search => <<"visible-b">>})),
        ?assertMatch({ok, #{aggregate := #{total := 1, execution := #{local := #{active := 0, queued := 1}}}}},
            loom_query:list(I, Other, Q)),
        ets:insert(Policy, {observe_capacity, deny}),
        {ok, #{aggregate := #{execution := Private}}} = loom_query:list(I, C, Q),
        ?assertMatch(#{local := #{active := 1, queued := 1, max_workers := null, limit_visible := false}}, Private),
        %% A hidden run can own the only worker. Never infer available slots
        %% from the visible counts, and never return its identity or lease.
        ok = loom_capacity_manager:release(Manager, RA, 5000),
        {ok, #{aggregate := #{execution := Shared}}} = loom_query:list(I, C, Q),
        ?assertMatch(#{local := #{active := 0, queued := 1}}, Shared),
        ?assertEqual(nomatch, binary:match(iolist_to_binary(json:encode(Shared)), Hidden)),
        ok = loom_capacity_manager:release(Manager, RH, 5000),
        ok = sys:suspend(Manager),
        try
            {ok, #{aggregate := #{execution := Unavailable}}} = loom_query:list(I, C, Q),
            ?assertMatch(#{local := #{status := unavailable, active := null, queued := null,
                as_of_unix_ms := null}, waiting_gates := 2}, Unavailable)
        after sys:resume(Manager) end,
        ets:insert(Policy, {read, deny}),
        ?assertMatch({ok, #{aggregate := #{total := 0, execution := #{operations := [],
            waiting_gates := 0, local := #{active := 0, queued := 0}}}}}, loom_query:list(I, C, Q)),
        ets:insert(Policy, {list, deny}),
        ?assertMatch({error, #{code := forbidden}}, loom_query:list(I, C, Q))
    end,
    with_instance(#{capacity => #{max_workers => 1}}, Check),
    with_postgres(fun() -> with_instance(#{storage => postgres_test, capacity => #{max_workers => 1}}, Check) end)
end}.

execution_fixture(I, C, Name, Status) ->
    %% Direct projection fixtures must not race asynchronous startup recovery.
    ok = gen_server:call(loom_instance:service(I, loom_instance_recovery), ready, 30000),
    O = loom_instance:options(I),
    P = loom_workflow:build(O, C, submission(Name, #{})), W = loom_workflow:metadata(P),
    Ids = maps:get(task_ids, W),
    States = #{maps:get(<<"draft">>, Ids) => Status,
        maps:get(<<"review">>, Ids) => waiting_dependencies, maps:get(<<"accept">>, Ids) => waiting_gate},
    ok = loom_store:put(loom_services:store(O), projects, P#project{planning_context =
        #{workflow => W#{created_at => 1000, statuses => States}}}), P#project.id.
execution_task(O, Id) ->
    {ok, P} = loom_store:get(loom_services:store(O), projects, Id),
    maps:get(<<"draft">>, maps:get(task_ids, loom_workflow:metadata(P))).

execution_bounds_test_() -> {timeout, 20, fun() -> with_instance(fun(I, Policy) ->
    O = loom_instance:options(I), Store = loom_services:store(O), C = context(),
    Id = execution_fixture(I, C, <<"bounded">>, running),
    {ok, P} = loom_store:get(Store, projects, Id),
    %% Projection budget is independent of run pagination and must not replace
    %% the valid run aggregate with invented zero counts.
    ?assertEqual(#{status => query_limit_exceeded},
        loom_execution_view:project(lists:duplicate(3334, P), O, C, #{}, 1000)),
    W = loom_workflow:metadata(P), D = maps:get(definition, W),
    [Draft, Review, Gate] = maps:get(steps, D),
    Versions = [P#project{planning_context = #{workflow => W#{definition => D#{steps =>
        [Draft#{operation_version => integer_to_binary(N)}, Review, Gate]}}}} || N <- lists:seq(1, 256)],
    ?assertEqual(#{status => query_limit_exceeded}, loom_execution_view:project(Versions, O, C, #{}, 1000)),
    Q = #{schema_version => 1, after_id => <<>>, limit => 1},
    {ok, #{aggregate := A}} = loom_query:list(I, C, Q), ?assertNot(maps:is_key(execution, A)),
    ets:insert(Policy, {observe_capacity, {pause, self()}}), Parent = self(),
    spawn(fun() -> Parent ! {execution_page, loom_query:list(I, C, Q#{include_execution => true})} end),
    Reader = receive {authorization_waiting, R} -> R after 5000 -> error(no_capacity_reader) end,
    %% Capacity policy must not run under the store transaction.
    ok = loom_store:put(Store, projects, P#project{status = failed}), Reader ! continue_authorization,
    receive {execution_page, Result} -> ?assertMatch({ok, #{aggregate := #{by_status := #{failed := 0}}}}, Result)
        after 5000 -> error(capacity_timeout) end
end) end}.

execution_live_queue_test_() -> {timeout, 30, fun() -> with_instance(#{capacity => #{max_workers => 1}}, fun(I, _) ->
    {ok, #{workflow_id := A}} = loom_control:submit(I, context(), submission(<<"live-a">>, #{<<"mode">> => <<"delayed">>})),
    {WA, _} = worker(A),
    {ok, #{workflow_id := B}} = loom_control:submit(I, context(), submission(<<"live-b">>, #{<<"mode">> => <<"delayed">>})),
    Q = #{schema_version => 1, after_id => <<>>, limit => 1, include_execution => true},
    await(fun() -> case loom_query:list(I, context(), Q) of
        {ok, #{aggregate := #{execution := #{local := #{active := 1, queued := 1}}}}} -> {ok, ready}; _ -> false end end),
    WA ! finish, {WB, _} = worker(B), WB ! finish,
    _ = await_status(I, A, waiting_for_approval), _ = await_status(I, B, waiting_for_approval),
    await(fun() -> case loom_query:list(I, context(), Q) of
        {ok, #{aggregate := #{execution := #{waiting_gates := 2, local := #{active := 0, queued := 0}}}}} -> {ok, settled}; _ -> false end end)
end) end}.

finish_history_test_() -> {timeout, 30, fun() -> each_history_store(1, fun(I, Policy) ->
    Options = loom_instance:options(I), Store = loom_services:store(Options), C = context(),
    Long = aggregate_fixture(Options, C, <<"long-running">>, 100, completed, 900),
    aggregate_fixture(Options, C, <<"failure">>, 1050, failed, 50),
    aggregate_fixture(Options, C, <<"cancel">>, 1700, cancelled, 100),
    aggregate_fixture(Options, C, <<"bad-clock">>, 1900, rejected, -1),
    aggregate_fixture(Options, C, <<"missing-finish">>, 1, failed, null),
    aggregate_fixture(Options, C, <<"upper-bound">>, 100, completed, 1900),
    aggregate_fixture(Options, C, <<"before-bound">>, 100, completed, 899),
    aggregate_fixture(Options, C, <<"suspended">>, 100, suspended, 900),
    Hidden = aggregate_fixture(Options, C, <<"hidden">>, 100, completed, 900),
    ets:insert(Policy, {{deny_read, Hidden}, true}),
    Other = C#{scope => (maps:get(scope, C))#{tenant => <<"other">>}},
    aggregate_fixture(Options, Other, <<"foreign">>, 100, completed, 900),
    Q = #{schema_version => 1, from_unix_ms => 1000, before_unix_ms => 2000, bucket_ms => 400},
    {ok, H} = loom_query:history(I, C, Q),
    ?assertMatch(#{time_basis := finished_at, complete := false, unplaced_terminal_count := 1,
        summary := #{total := 4, finishes_per_hour := 14400.0, failed_share_basis_points := 2500,
            duration := #{known_count := 3, unknown_count := 1, mean_ms := 350,
                min_ms := 50, max_ms := 900, p50_ms := 100, p95_ms := 900}},
        buckets := [#{total := 2, from_unix_ms := 1000, before_unix_ms := 1400},
            #{total := 0, duration := #{p95_ms := null}},
            #{total := 2, before_unix_ms := 2000, finishes_per_hour := 36000.0}]}, H),
    ?assertMatch({ok, #{summary := #{total := 1}, complete := true}},
        loom_query:history(I, C, Q#{search => <<"LONG-RUNNING">>})),
    ?assertMatch({ok, #{summary := #{total := 0}, unplaced_terminal_count := 0}},
        loom_query:history(I, C, Q#{status => waiting_for_approval})),
    ?assertMatch({ok, #{summary := #{total := 1}}}, loom_query:history(I, Other, Q)),
    %% Missing timestamps and denied candidates consume the pre-policy scan budget.
    ?assertMatch({error, #{code := query_limit_exceeded}}, loom_query:history(I, C, Q#{scan_limit => 5})),
    ?assertMatch({ok, _}, loom_query:history(I, C, Q#{scan_limit => 6})),
    %% Resumption changes current outcomes and removes the old finish observation.
    {ok, P} = loom_store:get(Store, projects, Long),
    ok = loom_store:put(Store, projects, P#project{status = active}),
    ?assertMatch({ok, #{summary := #{total := 3}}}, loom_query:history(I, C, Q)),
    ets:insert(Policy, {read, deny}),
    ?assertMatch({ok, #{complete := true, summary := #{total := 0}}}, loom_query:history(I, C, Q)),
    ets:insert(Policy, {list, deny}),
    ?assertMatch({error, #{code := forbidden}}, loom_query:history(I, C, Q))
end) end}.

finish_history_boundaries_test_() -> {timeout, 15, fun() -> with_instance(fun(I, _) ->
    Q = #{schema_version => 1, from_unix_ms => 0, before_unix_ms => 120, bucket_ms => 1},
    {ok, H} = loom_query:history(I, context(), Q),
    ?assertEqual(120, length(maps:get(buckets, H))),
    ?assertMatch(#{summary := #{total := 0, failed_share_basis_points := null,
        duration := #{known_count := 0, unknown_count := 0, p50_ms := null}}}, H),
    [ ?assertMatch({error, #{code := invalid_input}}, loom_query:history(I, context(), Bad)) || Bad <-
        [Q#{before_unix_ms => 121}, Q#{before_unix_ms => 0}, Q#{bucket_ms => 0},
            Q#{bucket_ms => 1.0}, Q#{scan_limit => 200001}, maps:remove(from_unix_ms, Q)] ]
end) end}.

finish_history_snapshot_test_() -> {timeout, 30, fun() -> each_history_store(1, fun(I, Policy) ->
    Options = loom_instance:options(I), Store = loom_services:store(Options),
    Id = aggregate_fixture(Options, context(), <<"history-snapshot">>, 100, completed, 900),
    Q = #{schema_version => 1, from_unix_ms => 1000, before_unix_ms => 2000, bucket_ms => 1000},
    ets:insert(Policy, {read, {pause, self()}}), Parent = self(),
    spawn(fun() -> Parent ! {finish_history, loom_query:history(I, context(), Q)} end),
    Reader = receive {authorization_waiting, Pid} -> Pid after 5000 -> error(no_reader) end,
    ets:delete(Policy, read),
    {ok, P} = loom_store:get(Store, projects, Id),
    ok = loom_store:put(Store, projects, P#project{status = active}),
    Reader ! continue_authorization,
    receive {finish_history, Result} -> ?assertMatch({ok, #{summary := #{total := 1}}}, Result)
        after 5000 -> error(history_timeout) end,
    ?assertMatch({ok, #{summary := #{total := 0}}}, loom_query:history(I, context(), Q))
end) end}.

aggregate_cohort_test_() -> {timeout, 30, fun() -> each_history_store(1, fun(I, Policy) ->
    Options = loom_instance:options(I), Store = loom_services:store(Options), C = context(),
    %% Fixed timestamps, outcomes and absent legacy duration evidence. No dispatch.
    [aggregate_fixture(Options, C, integer_to_binary(N), 1000, completed, 20) || N <- lists:seq(1, 25)],
    aggregate_fixture(Options, C, <<"failed">>, 1500, failed, null),
    aggregate_fixture(Options, C, <<"suspended">>, 1500, suspended, 99),
    aggregate_fixture(Options, C, <<"waiting">>, 1500, active, null),
    aggregate_fixture(Options, C, <<"too-old">>, 999, completed, 900),
    aggregate_fixture(Options, C, <<"upper-bound">>, 2000, completed, 900),
    Hidden = aggregate_fixture(Options, C, <<"denied">>, 1000, completed, 900),
    ets:insert(Policy, {{deny_read, Hidden}, true}),
    Other = C#{scope => (maps:get(scope, C))#{tenant => <<"other">>}},
    aggregate_fixture(Options, Other, <<"private-tenant">>, 1000, completed, 900),
    Q = #{schema_version => 1, created_from_unix_ms => 1000, created_before_unix_ms => 2000},
    {ok, A} = loom_query:aggregate(I, C, Q),
    ?assertMatch(#{total := 28, by_status := #{completed := 25, failed := 1, suspended := 1,
        waiting_for_approval := 1, running := 0}, terminal_duration := #{known_count := 25,
        unknown_count := 1, mean_ms := 20, min_ms := 20, max_ms := 20}}, A),
    LQ = Q#{after_id => <<>>, limit => 20},
    {ok, Page1} = loom_query:list(I, C, LQ),
    {ok, Page2} = loom_query:list(I, C, LQ#{after_id => maps:get(next_cursor, Page1)}),
    ?assertEqual(20, length(maps:get(workflows, Page1))),
    ?assertEqual(8, length(maps:get(workflows, Page2))),
    ?assertEqual(28, maps:get(total, maps:get(aggregate, Page2))),
    ?assertEqual(28, length(lists:usort([maps:get(workflow_id, R) || R <-
        maps:get(workflows, Page1) ++ maps:get(workflows, Page2)]))),
    ?assertMatch({ok, #{total := 25}}, loom_query:aggregate(I, C, Q#{status => completed})),
    ?assertMatch({ok, #{total := 1}}, loom_query:aggregate(I, C, Q#{search => <<"FAILED">>})),
    ?assertMatch({ok, #{total := 0, terminal_duration := #{mean_ms := null, known_count := 0}}},
        loom_query:aggregate(I, C, Q#{search => <<"missing">>})),
    ?assertMatch({ok, #{total := 1}}, loom_query:aggregate(I, Other, Q)),
    ets:insert(Policy, {read, deny}),
    ?assertMatch({ok, #{total := 0}}, loom_query:aggregate(I, C, Q)),
    ets:insert(Policy, {list, deny}),
    ?assertMatch({error, #{code := forbidden}}, loom_query:aggregate(I, C, Q)),
    ?assertEqual(32, length(loom_store:list(Store, projects)))
end) end}.

aggregate_snapshot_race_test_() -> {timeout, 30, fun() -> each_history_store(1, fun(I, Policy) ->
    Options = loom_instance:options(I), Store = loom_services:store(Options),
    Id = aggregate_fixture(Options, context(), <<"snapshot-race">>, 1000, completed, 20),
    Q = #{schema_version => 1, created_from_unix_ms => 1000, created_before_unix_ms => 2000,
        after_id => <<>>, limit => 20},
    ets:insert(Policy, {read, {pause, self()}}), Parent = self(),
    spawn(fun() -> Parent ! {cohort_page, loom_query:list(I, context(), Q)} end),
    Reader = receive {authorization_waiting, Pid} -> Pid after 5000 -> error(no_reader) end,
    %% A writer must not be blocked by a host callback inside a read transaction.
    ets:delete(Policy, read),
    {ok, P} = loom_store:get(Store, projects, Id),
    ok = loom_store:put(Store, projects, P#project{status = failed}),
    Reader ! continue_authorization,
    receive {cohort_page, Result} ->
        ?assertMatch({ok, #{workflows := [#{status := completed}],
            aggregate := #{by_status := #{completed := 1, failed := 0}}}}, Result)
        after 5000 -> error(cohort_timeout) end,
    ?assertMatch({ok, #{workflows := [#{status := failed}],
        aggregate := #{by_status := #{completed := 0, failed := 1}}}}, loom_query:list(I, context(), Q))
end) end}.

creation_pagination_test_() -> {timeout, 30, fun() -> each_history_store(1, fun(I, Policy) ->
    Options = loom_instance:options(I), C = context(),
    Older = aggregate_fixture(Options, C, <<"old">>, 1000, completed, 20),
    Ties = [aggregate_fixture(Options, C, Name, 1500, completed, 20) || Name <- [<<"tie-a">>, <<"tie-b">>]],
    Newer = aggregate_fixture(Options, C, <<"new">>, 1999, completed, 20),
    Hidden = aggregate_fixture(Options, C, <<"hidden">>, 1998, completed, 20),
    ets:insert(Policy, {{deny_read, Hidden}, true}),
    Q = #{schema_version => 1, after_id => <<>>, limit => 2, order => created_desc,
        created_from_unix_ms => 1000, created_before_unix_ms => 2000, scan_limit => 6},
    {ok, First} = loom_query:list(I, C, Q), Cursor = maps:get(next_cursor, First),
    _ = aggregate_fixture(Options, C, <<"inserted-between-pages">>, 1999, completed, 20),
    {ok, Second} = loom_query:list(I, C, Q#{cursor => Cursor}),
    ?assertEqual([Newer] ++ lists:reverse(lists:sort(Ties)) ++ [Older],
        [maps:get(workflow_id, S) || S <- maps:get(workflows, First) ++ maps:get(workflows, Second)]),
    ?assertEqual(5, maps:get(total, maps:get(aggregate, Second))),
    ?assertEqual(false, maps:get(has_more, Second)),
    [ ?assertMatch({error, #{code := invalid_cursor}}, loom_query:list(I, C, Bad)) || Bad <-
        [Q#{cursor => <<"not a cursor">>}, Q#{cursor => Cursor, search => <<"new">>},
         Q#{cursor => Cursor, created_before_unix_ms => 1999}] ],
    Other = C#{scope => (maps:get(scope, C))#{tenant => <<"other">>}},
    ?assertMatch({error, #{code := invalid_cursor}}, loom_query:list(I, Other, Q#{cursor => Cursor})),
    ?assertMatch({error, #{code := query_limit_exceeded}}, loom_query:list(I, C, Q#{scan_limit => 4})),
    %% Selectivity/denial cannot turn an oversized range into incomplete totals.
    ?assertMatch({error, #{code := query_limit_exceeded}}, loom_query:list(I, C, Q#{scan_limit => 4, search => <<"no-match">>})),
    ?assertMatch({ok, #{aggregate := #{total := 1}}}, loom_query:list(I, C,
        Q#{scan_limit => 1, created_before_unix_ms => 1500})),
    ets:insert(Policy, {read, deny}),
    ?assertMatch({ok, #{workflows := [], aggregate := #{total := 0}}}, loom_query:list(I, C, Q#{cursor => Cursor}))
end) end}.

aggregate_fixture(Options, Context, Name, Created, Status, Duration) ->
    P = loom_workflow:build(Options, Context, submission(Name, #{})),
    W0 = (loom_workflow:metadata(P))#{created_at => Created, statuses => #{<<"accept">> => waiting_gate}},
    W = case Duration of null -> W0; _ -> W0#{finished_at => Created + Duration} end,
    ok = loom_store:put(loom_services:store(Options), projects,
        P#project{status = Status, planning_context = #{workflow => W}}),
    P#project.id.

dashboard_projection_test_() -> {timeout, 15, fun() -> with_instance(fun(I, _) ->
    C = context(),
    {ok, #{workflow_id := Id}} = loom_control:submit(I, C, submission(<<"Find-Me">>, #{})),
    S = await_status(I, Id, waiting_for_approval),
    {ok, _} = loom_control:submit(I, C, submission(<<"other-run">>, #{})),
    Q = #{schema_version => 1, after_id => <<>>, limit => 1, search => <<"FIND-ME">>, status => waiting_for_approval},
    {ok, Page} = loom_query:list(I, C, Q),
    ?assertEqual([Id], [maps:get(workflow_id, R) || R <- maps:get(workflows, Page)]),
    ?assertEqual(false, maps:get(has_more, Page)),
    [Draft | _] = maps:get(steps, S),
    [Attempt] = maps:get(attempts, Draft),
    ?assertEqual(completed, maps:get(status, Attempt)),
    ?assert(is_integer(maps:get(started_at_unix_ms, Attempt))),
    ?assert(is_integer(maps:get(duration_ms, Attempt))),
    ?assertEqual(false, maps:is_key(location, Attempt)),
    ?assertEqual(false, maps:is_key(adapter, Attempt)),
    {ok, _} = loom_control:decide_gate(I, C, decision(S, lists:last(maps:get(steps, S)), approve)),
    Done = await_status(I, Id, completed),
    timer:sleep(5),
    ?assertEqual(maps:get(duration_ms, Done), maps:get(duration_ms, snapshot(I, Id))),
    ?assert(is_integer(maps:get(finished_at_unix_ms, Done))),
    ?assertMatch({ok, #{workflows := []}}, loom_query:list(I, C, Q))
end) end}.

attempt_evidence_test_() -> {timeout, 15, fun() -> with_instance(fun(I, Policy) ->
    C = context(),
    {ok, #{workflow_id := Id}} = loom_control:submit(I, C, submission(<<"evidence">>, #{})),
    S = await_status(I, Id, waiting_for_approval),
    [Draft, Review | _] = maps:get(steps, S),
    [A] = maps:get(attempts, Draft), [Other] = maps:get(attempts, Review),
    Q = #{schema_version => 1, workflow_id => Id, step_id => <<"draft">>, attempt_id => maps:get(attempt_id, A)},
    {ok, Evidence} = loom_query:attempt(I, C, Q),
    ?assertEqual(#{<<"draft">> => <<"draft-v1">>}, maps:get(output, Evidence)),
    ?assertEqual(#{}, maps:get(<<"workflow">>, maps:get(input, Evidence))),
    ?assertEqual(true, maps:get(input_available, Evidence)),
    ?assertEqual(0, maps:get(log_captured_bytes, Evidence)),
    ?assertNot(maps:is_key(receipt_ref, Evidence)),
    ?assertMatch({error, #{code := not_found}}, loom_query:attempt(I, C, Q#{attempt_id => maps:get(attempt_id, Other)})),
    ?assertMatch({error, #{code := not_found}}, loom_query:attempt(I, C, Q#{step_id => <<"missing">>})),
    Wrong = C#{scope => (maps:get(scope, C))#{tenant => <<"other">>}},
    ?assertMatch({error, #{code := not_found}}, loom_query:attempt(I, Wrong, Q)),
    ?assertMatch({error, #{code := invalid_input}}, loom_query:attempt(I, C, Q#{attempt_id => 123})),
    ets:insert(Policy, {read, deny}),
    ?assertMatch({error, #{code := forbidden}}, loom_query:attempt(I, C, Q)),
    ets:delete(Policy, read),
    {ok, #{workflow_id := OtherId}} = loom_control:submit(I, C, submission(<<"other-evidence">>, #{})),
    _ = await_status(I, OtherId, waiting_for_approval),
    ?assertMatch({error, #{code := not_found}}, loom_query:attempt(I, C, Q#{workflow_id => OtherId})),
    Store = loom_services:store(loom_instance:dependencies(I)),
    {ok, E} = loom_store:get(Store, executions, maps:get(attempt_id, A)),
    Intent = maps:get(intent, E#execution.result), Result = maps:get(operation_result, E#execution.result),
    Large = binary:copy(<<"x">>, 17000),
    %% A retained byte tail starts inside a UTF-8 character; retain valid text.
    Log = <<"prefix", 16#e2, 16#82, 16#ac, (binary:copy(<<"x">>, 16383))/binary>>,
    Modified = E#execution{output = Log, result = #{intent => Intent#{input => Large},
        operation_result => Result#{output => Large, receipt_ref => <<"private-receipt">>}}},
    ok = loom_store:put(Store, executions, Modified),
    {ok, Bounded} = loom_query:attempt(I, C, Q),
    ?assertEqual(true, maps:get(input_omitted, Bounded)),
    ?assertEqual(true, maps:get(output_omitted, Bounded)),
    ?assertEqual(64, byte_size(maps:get(output_digest, Bounded))),
    ?assertEqual(true, maps:get(log_truncated, Bounded)),
    ?assertEqual(16383, maps:get(log_excerpt_bytes, Bounded)),
    ?assertEqual(unknown, maps:get(log_redaction, Bounded)),
    ?assertEqual(nomatch, binary:match(iolist_to_binary(json:encode(Bounded)), <<"private-receipt">>)),
    ok = loom_store:put(Store, executions, Modified#execution{output = <<255>>}),
    {ok, Invalid} = loom_query:attempt(I, C, Q),
    ?assertEqual(false, maps:get(log_text_available, Invalid)),
    ?assertEqual(null, maps:get(log_excerpt, Invalid)),
    %% Older records can lack an intent/result. Never reconstruct guessed input.
    ok = loom_store:put(Store, executions, E#execution{result = #{}}),
    {ok, Missing} = loom_query:attempt(I, C, Q),
    ?assertEqual(false, maps:get(input_available, Missing)),
    ?assertEqual(false, maps:get(output_available, Missing)),
    %% A historical store may contain more attempts than today's executor admits.
    lists:foreach(fun(N) -> loom_store:put(Store, executions,
        E#execution{id = <<"historical-", (integer_to_binary(N))/binary>>, attempt = N}) end, lists:seq(2, 7)),
    [Projected | _] = maps:get(steps, snapshot(I, Id)),
    ?assertEqual(7, maps:get(attempt_count, Projected)),
    ?assertEqual([3, 4, 5, 6, 7], [maps:get(number, Item) || Item <- maps:get(attempts, Projected)]),
    ?assertNot(maps:is_key(input, Projected)),
    ?assertMatch({ok, _}, loom_query:attempt(I, C, Q))
end) end}.

activity_test_() -> {timeout, loom_pg_test_instance:timeout(30), fun() ->
    with_instance(#{activity => #{module => ?MODULE, options => #{}}}, fun(I, Policy) ->
        {ok, #{workflow_id := Id}} = loom_control:submit(I, context(), loom_pg_test_instance:burst_command(submission(<<"activity">>, #{<<"mode">> => <<"activity">>}))),
        {Worker, Emit, AttemptId} = activity_worker(Id),
        Record = #{schema_version => 1, kind => log, level => info, text => <<"secret-value">>},
        Q = #{schema_version => 1, workflow_id => Id, step_id => <<"draft">>, attempt_id => AttemptId, after_sequence => 0, limit => 64},
        ?assertMatch({error, #{code := forbidden}}, Emit(Record)),
        ?assertMatch({ok, #{sequence := 1}}, emit(Worker, Record)),
        {ok, Page} = loom_query:activity(I, context(), Q),
        [First] = maps:get(entries, Page),
        ?assertEqual(<<"[REDACTED]">>, maps:get(text, First)),
        ?assertEqual(applied, maps:get(redaction, First)),
        ?assertEqual(false, maps:get(gap, Page)),
        ?assertEqual(1, maps:get(next_cursor, Page)),
        ?assertMatch({error, #{code := invalid_activity}}, emit(Worker, Record#{text => binary:copy(<<"x">>, 2049)})),
        ?assertMatch({error, #{code := invalid_activity}}, emit(Worker, Record#{metadata => #{<<"x">> => binary:copy(<<"y">>, 5000)}})),
        ?assertMatch({error, #{code := redaction_failed}}, emit(Worker, Record#{text => <<"redactor-error">>})),
        ?assertMatch({error, #{code := redaction_failed}}, emit(Worker, Record#{text => <<"redactor-invalid">>})),
        ?assertMatch({ok, #{sequence := 2}}, emit(Worker, Record#{text => <<"private-reasoning">>})),
        {ok, Withheld} = loom_query:activity(I, context(), Q#{after_sequence => 1}),
        ?assertEqual(withheld, maps:get(redaction, hd(maps:get(entries, Withheld)))),
        ets:insert(Policy, {activity_append, deny}),
        ?assertMatch({error, #{code := forbidden}}, emit(Worker, Record)),
        ets:delete(Policy, activity_append),
        ets:insert(Policy, {read, deny}),
        ?assertMatch({error, #{code := forbidden}}, loom_query:activity(I, context(), Q)),
        ets:delete(Policy, read),
        Wrong = (context())#{scope => (maps:get(scope, context()))#{tenant => <<"other">>}},
        ?assertMatch({error, #{code := not_found}}, loom_query:activity(I, Wrong, Q)),
        ?assertMatch({error, #{code := not_found}}, loom_query:activity(I, context(), Q#{step_id => <<"review">>})),
        ?assertMatch({error, #{code := invalid_input}}, loom_query:activity(I, context(), Q#{limit => 65})),
        ?assertMatch({error, #{code := invalid_input}}, loom_query:activity(I, context(), Q#{after_sequence => -1})),
        Worker ! {burst, self(), 1023, Record#{text => binary:copy(<<"x">>, 2048)}},
        receive {burst_result, Last} -> ?assertMatch({error, #{code := capture_limit_reached}}, Last) after loom_pg_test_instance:timeout(10000) -> error(burst_timeout) end,
        {ok, Bounded} = loom_query:activity(I, context(), Q),
        ?assertEqual(64, length(maps:get(entries, Bounded))),
        ?assertEqual(961, maps:get(first_sequence, Bounded)),
        ?assertEqual(1024, maps:get(next_cursor, Bounded)),
        ?assertEqual(true, maps:get(gap, Bounded)),
        ?assertEqual(true, maps:get(capture_limit_reached, Bounded)),
        ?assert(iolist_size(json:encode(Bounded)) < 262144),
        {ok, Catchup} = loom_query:activity(I, context(), Q#{after_sequence => 1000, limit => 2}),
        ?assertEqual([1001, 1002], [maps:get(sequence, E) || E <- maps:get(entries, Catchup)]),
        ?assertEqual(true, maps:get(has_more, Catchup)),
        ?assertEqual(false, maps:get(gap, Catchup)),
        {ok, Ahead} = loom_query:activity(I, context(), Q#{after_sequence => 2000}),
        ?assertEqual(true, maps:get(cursor_ahead, Ahead)),
        Worker ! finish,
        _ = await_status(I, Id, waiting_for_approval),
        ?assertEqual({ok, Bounded}, loom_query:activity(I, context(), Q))
    end),
    with_instance(fun(I, _) ->
        {ok, #{workflow_id := Id}} = loom_control:submit(I, context(), submission(<<"disabled">>, #{})),
        S = await_status(I, Id, waiting_for_approval),
        [Draft | _] = maps:get(steps, S), [Attempt] = maps:get(attempts, Draft),
        ?assertMatch({ok, #{capture_enabled := false, entries := []}}, loom_query:activity(I, context(),
            #{schema_version => 1, workflow_id => Id, step_id => <<"draft">>, attempt_id => maps:get(attempt_id, Attempt), after_sequence => 0, limit => 64}))
    end)
end}.

activity_recovery_test_() -> {timeout, 30, fun() -> with_postgres(fun() ->
    with_instance(#{storage => postgres_test, activity => #{module => ?MODULE, options => #{}}}, fun(I, _) ->
        {ok, #{workflow_id := Id}} = loom_control:submit(I, context(), submission(<<"activity-durable">>, #{<<"mode">> => <<"activity">>})),
        {Worker, _, AttemptId} = activity_worker(Id),
        ?assertMatch({ok, #{sequence := 1}}, emit(Worker, #{schema_version => 1, kind => log, level => info, text => <<"secret-value">>})),
        Options = loom_instance:options(I),
        stop(I), loom_pg_test_instance:checkpoint(),
        Restart = (maps:with([operations, authorization, activity], Options))#{id => maps:get(instance_id, Options), storage => postgres_test},
        {ok, I2} = loom_pg_test_instance:start_link(Restart), unlink(I2),
        try
            _ = await_status(I2, Id, suspended),
            {ok, Page} = loom_query:activity(I2, context(), #{schema_version => 1, workflow_id => Id,
                step_id => <<"draft">>, attempt_id => AttemptId, after_sequence => 0, limit => 64}),
            ?assertEqual([<<"[REDACTED]">>], [maps:get(text, E) || E <- maps:get(entries, Page)]),
            ?assertEqual(1, maps:get(next_cursor, Page))
        after stop(I2) end
    end)
end) end}.

activity_worker(Id) -> receive {activity_started, Id, Worker, Emit, AttemptId} -> {Worker, Emit, AttemptId} after 5000 -> error(activity_timeout) end.
emit(Worker, Record) -> Worker ! {emit, self(), Record}, receive {emitted, Result} -> Result after 5000 -> error(emit_timeout) end.
activity_loop(Emit) -> receive
    {emit, From, Record} -> From ! {emitted, Emit(Record)}, activity_loop(Emit);
    {burst, From, Count, Record} -> Last = lists:foldl(fun(_, _) -> Emit(Record) end, undefined, lists:seq(1, Count)), From ! {burst_result, Last}, activity_loop(Emit);
    finish -> ok
end.
redact(#{text := <<"redactor-error">>}, _) -> error(secret_failure);
redact(#{text := <<"redactor-invalid">>}, _) -> {ok, #{private => secret}};
redact(#{text := <<"private-reasoning">>}, _) -> drop;
redact(#{text := Text} = Record, _) -> {ok, Record#{text => binary:replace(Text, <<"secret-value">>, <<"[REDACTED]">>, [global])}}.

execute(Envelope, #{test_pid := TestPid} = OperationOptions) ->
    Input = maps:get(<<"workflow">>, maps:get(input, Envelope)),
    Op = maps:get(operation, Envelope),
    Retry = maps:is_key(retry_of, Envelope),
    case Retry of true -> TestPid ! {retry_started, maps:get(workflow_id, Envelope), Envelope}; false -> ok end,
    Mode = case (Retry andalso maps:get(<<"retry_success">>, Input, false)) orelse
            (Op =:= <<"fixture.review">> andalso maps:get(<<"resume_review">>, Input, false)) of
        true -> <<"immediate">>; false -> maps:get(<<"mode">>, Input, <<"immediate">>) end,
    case {Op, Mode} of
        {<<"fixture.draft">>, <<"delayed">>} -> TestPid ! {operation_started, maps:get(workflow_id, Envelope), self(), Envelope}, receive finish -> ok end;
        {<<"fixture.draft">>, <<"activity">>} ->
            Emit = maps:get(loom_activity, OperationOptions),
            TestPid ! {activity_started, maps:get(workflow_id, Envelope), self(), Emit, maps:get(attempt_id, Envelope)},
            activity_loop(Emit);
        _ -> ok
    end,
    Output = case Op of
        <<"fixture.draft">> -> #{<<"draft">> => <<"draft-v1">>};
        <<"fixture.review">> -> #{<<"approved">> => true, <<"candidate">> => maps:get(<<"draft">>, maps:get(<<"dependencies">>, maps:get(input, Envelope)))}
    end,
    BaseResult = (maps:with([schema_version, instance_id, scope, workflow_id, task_id, attempt_id, operation_id, generation, input_digest], Envelope))#{outcome => completed, output => Output},
    Result = case maps:get(effect, Envelope) of
        read_only -> BaseResult;
        _ -> BaseResult#{receipt_ref => <<"verified-effect-receipt">>}
    end,
    case Mode of
        <<"exception">> -> error(provider_interrupted);
        <<"forged_receipt">> -> Result#{receipt_ref => <<"forged">>};
        <<"failed">> -> Result#{outcome => failed};
        <<"uncertain">> -> Result#{outcome => uncertain};
        <<"running">> -> Result#{outcome => running};
        <<"invalid_identity">> -> Result#{generation => 999};
        <<"large_valid">> -> Result#{output => binary:copy(<<"x">>, 600000)};
        <<"oversized">> -> Result#{output => binary:copy(<<"x">>, 5000)};
        _ -> Result
    end.
authorize(Action, #{actor := #{authority_ref := <<"host-grant">>}}, Resource, #{policy := Policy}) ->
    case {ets:lookup(Policy, Action), Action, Resource} of
        {[{_, deny}], _, _} -> deny;
        {[{_, revoke_bulk}], cancel, _} -> ets:insert(Policy, {bulk_cancel, deny}), allow;
        {[{_, revoke_bulk}], retry, _} -> ets:insert(Policy, {bulk_retry, deny}), allow;
        {[{_, {pause, TestPid}}], _, _} ->
            TestPid ! {authorization_waiting, self()},
            receive continue_authorization -> allow after 5000 -> deny end;
        {_, read, #{workflow_id := Id}} ->
            case ets:lookup(Policy, {deny_read, Id}) of [] -> allow; _ -> deny end;
        {_, correct_usage, #{command := #{receipt_ref := Ref}}} ->
            case ets:lookup(Policy, {correction_receipt, Ref}) of
                [{_, Resource}] -> allow; _ -> deny
            end;
        {_, settle_usage, #{result := #{receipt_ref := Ref}}} when Ref =:= <<"verified-submission">>; Ref =:= <<"verified-inspection">> -> allow;
        {_, settle_usage, _} -> deny;
        {_, submit_complete, #{result := #{receipt_ref := <<"verified-submission">>}}} -> allow;
        {_, submit_complete, _} -> deny;
        {_, gate_decision, #{command := #{receipt_ref := <<"host-receipt">>}}} -> allow;
        {_, gate_decision, _} -> deny;
        {_, Action, #{result := #{receipt_ref := <<"verified-inspection">>}}} when Action =:= reconcile_complete; Action =:= cancel_effect_complete -> allow;
        {_, cancel_effect_complete, _} -> deny;
        {_, reconcile_complete, _} -> deny;
        {_, complete, #{result := #{receipt_ref := <<"verified-effect-receipt">>}}} -> allow;
        {_, complete, #{result := _}} -> deny;
        _ -> allow
    end;
authorize(_, _, _, _) -> deny.

with_instance(Fun) -> with_instance(#{}, Fun).
with_instance(Overrides, Fun) ->
    Policy = ets:new(workflow_policy, [public, set]),
    Entry = #{module => ?MODULE, options => #{test_pid => self()}, effect => read_only},
    {ok, I} = loom_pg_test_instance:start_link(maps:merge(#{id => unique_id(), storage => ets,
        authorization => #{module => ?MODULE, options => #{policy => Policy}},
        operations => #{{<<"fixture.draft">>, <<"1">>} => Entry, {<<"fixture.review">>, <<"1">>} => Entry}}, Overrides)),
    unlink(I),
    try Fun(I, Policy) after stop(I), ets:delete(Policy) end.
unique_id() -> <<"fixture-", (integer_to_binary(erlang:unique_integer([positive, monotonic])))/binary>>.
stop(I) -> case is_process_alive(I) of true -> gen_server:stop(I, shutdown, 10000); false -> ok end.
context() -> #{schema_version => 1, scope => #{application => <<"fixture">>, tenant => <<"tenant">>, resource => <<"resource">>}, actor => #{id => <<"host-user">>, authority_ref => <<"host-grant">>}}.
definition() -> {ok, [D]} = file:consult("test/fixtures/embedded_workflow.term"), D.
submission(Id, Input) -> #{schema_version => 1, command_id => Id, host_run_id => Id, definition => definition(), input => Input}.
query(Id) -> #{schema_version => 1, workflow_id => Id}.
snapshot(I, Id) -> {ok, S} = loom_query:get(I, context(), query(Id)), S.
await_status(I, Id, Status) -> await(fun() -> S = snapshot(I, Id), case maps:get(status, S) of Status -> {ok, S}; _ -> false end end).
await_step(I, Id, Step, Status) -> await(fun() -> S = snapshot(I, Id), case [R || R <- maps:get(steps, S), maps:get(id, R) =:= Step, maps:get(status, R) =:= Status] of [_] -> {ok, S}; _ -> false end end).
await(Fun) -> await(Fun, 500).
await(_, 0) -> error(await_timeout);
await(Fun, N) -> case Fun() of {ok, Value} -> Value; false -> timer:sleep(10), await(Fun, N - 1) end.
worker(Id) -> receive {operation_started, Id, W, E} -> {W, E} after 5000 -> error(worker_timeout) end.
decision(S, Step, Decision) -> (maps:with([gate_id, candidate_digest, evidence_digest, policy_version], maps:get(gate, Step)))#{schema_version => 1, command_id => <<"gate-decision">>, workflow_id => maps:get(workflow_id, S), expected_revision => maps:get(revision, S), decision => Decision, receipt_ref => <<"host-receipt">>}.
all_events(I, Id, Cursor, Acc) ->
    {ok, Page} = loom_query:events(I, context(), #{schema_version => 1, workflow_id => Id, after_sequence => Cursor, limit => 2}),
    Next = Acc ++ maps:get(events, Page),
    case maps:get(has_more, Page) of true -> all_events(I, Id, maps:get(next_cursor, Page), Next); false -> Next end.

fixture_usage(Envelope, Result, Key) ->
    case maps:find(Key, maps:get(<<"workflow">>, maps:get(input, Envelope))) of
        {ok, Usage} -> Result#{usage_microunits => Usage}; error -> Result
    end.
