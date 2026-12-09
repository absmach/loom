%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% PG-3 accumulated evidence: native lifecycle, exact hydration, atomicity and
%% compatibility with inline schema-6 records. No public payload cap is raised.
-module(loom_pg_collections_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("loom_store/include/loom_store.hrl").
-export([postgres/1]).

inline_marker_key_test() ->
    P = #project{id = <<"inline">>, planning_context = #{workflow => #{commands =>
        #{<<"loom.pg.collection">> => #{reply => old}, <<"count">> => #{reply => another}}}}},
    ?assertEqual(P, loom_pg_collections:hydrate(undefined, P)),
    E = #execution{result = #{<<"loom.pg.collection">> => <<"host-extension">>}},
    ?assertEqual(E, loom_pg_collections:hydrate(undefined, E)).

postgres(Pool) ->
    {ok, H} = loom_store_pg:open(<<"collections">>, Pool),
    try
        P = #project{id = <<"w">>},
        ok = loom_store:put(H, projects, P),
        Task = lifecycle(H),
        ?assertEqual({error, invalid_store_value}, loom_pg_codec:encode(Task)),
        %% Many individually small receipts can also exceed the parent cap.
        Commands = maps:from_list([{integer_to_binary(N), #{digest => binary:copy(<<"d">>, 64),
            reply => #{accepted => true}, audit => binary:copy(<<"e">>, 32768)}} || N <- lists:seq(1, 100)]),
        Project = P#project{planning_context = #{workflow => #{commands => Commands}}},
        ?assertEqual({error, invalid_store_value}, loom_pg_codec:encode(Project)),
        ok = loom_store:put(H, projects, Project),
        exact(H, Project, Task),
        rollback(H, Project, Task),
        unchanged(H, Task),
        snapshot(H, Task),
        post_commit_failure(H),
        {OriginalAttempt, CombinedAttempt} = combined_attempt(H),
        inline(H),
        isolation(Pool, Project, Task),
        corruption(H, Task),
        %% Close/reopen exercises persisted markers, not an in-memory cache.
        close(H),
        {ok, H2} = loom_store_pg:open(<<"collections">>, Pool),
        try
            exact(H2, Project, Task),
            ?assertEqual({ok, CombinedAttempt}, loom_store:get(H2, executions, <<"4">>)),
            inline_attempt(H2, OriginalAttempt), cleanup(H2, Task)
        after close(H2) end
    after try close(H) catch _:_ -> ok end end.

lifecycle(H) ->
    T0 = #task{id = <<"t">>, project_id = <<"w">>, worker_type = operation, status = ready},
    lists:foldl(fun(N, T) ->
        %% Exercise native task persistence and atomic attempt/event commit on
        %% each new lifecycle, retaining four separate validated 1 MiB outputs.
        Envelope = #{schema_version => 1, instance_id => <<"collections">>,
            scope => #{application => <<"a">>, tenant => <<"t">>, resource => <<"r">>},
            workflow_id => <<"w">>, task_id => <<"t">>, attempt_id => integer_to_binary(N),
            operation_id => integer_to_binary(N), generation => N, input_digest => binary:copy(<<"a">>, 64),
            operation => <<"fixture">>, operation_version => <<"1">>, effect => read_only,
            deadline_unix_ms => erlang:system_time(millisecond) + 60000, input => null, max_output_bytes => 1048576},
        R = (maps:with([schema_version, instance_id, scope, workflow_id, task_id, attempt_id,
            operation_id, generation, input_digest], Envelope))#{outcome => failed, output => binary:copy(<<"x">>, 1048000)},
        ?assertMatch({ok, _}, loom_protocol:validate_result(Envelope, R)),
        E = #execution{id = integer_to_binary(N), project_id = <<"w">>, task_id = <<"t">>,
            attempt = N, status = failed, result = #{operation_result => R}},
        {ok, Worker} = loom_task:resume_link(T#task{status = ready}, undefined, #{store => H}),
        try
            ok = loom_task:start_running(Worker),
            ok = loom_task:with_execution(Worker, {complete_running, #{operation_result => R}}, E),
            Saved = loom_task:get_task(Worker),
            ?assertEqual(N, length(Saved#task.execution_history)),
            ?assertEqual({ok, Saved}, loom_store:get(H, tasks, <<"t">>)),
            ?assertEqual({ok, E}, loom_store:get(H, executions, E#execution.id)), Saved
        after gen_statem:stop(Worker) end
    end, T0, lists:seq(1, 4)).

exact(H, P, T) ->
    ?assertEqual({ok, P}, loom_store:get(H, projects, P#project.id)),
    ?assertEqual({ok, T}, loom_store:get(H, tasks, T#task.id)),
    ?assert(lists:member(P, loom_store:list(H, projects))),
    ?assertEqual([T], loom_store:workflow_records(H, tasks, P#project.id)),
    {Page, done} = loom_store:recovery_page(H, first, 10),
    ?assert(lists:member(P, Page)).

rollback(H, P, T) ->
    ?assertError(collection_rollback, loom_store:transaction(H, fun() ->
        ok = loom_store:put(H, tasks, T#task{execution_history = [changed]}),
        ok = loom_store:put(H, projects, P#project{planning_context = #{workflow => #{commands => #{<<"new">> => receipt}}}}),
        error(collection_rollback)
    end)),
    exact(H, P, T),
    %% Oversize child failure rolls back preceding children, parent and counter.
    Before = loom_store:next_event_id(H),
    ?assertError({postgres, invalid_store_value}, loom_store:transaction(H, fun() ->
        _ = loom_store:next_event_id(H),
        loom_store:put(H, tasks, T#task{execution_history = [changed, binary:copy(<<"z">>, 4194304)]})
    end)),
    ?assertEqual(Before + 1, loom_store:next_event_id(H)), exact(H, P, T).

unchanged(H, T) ->
    Before = sql(H, "SELECT ordinal,xmin::text FROM loom.task_history WHERE instance_id=$1 ORDER BY ordinal", []),
    ok = loom_store:put(H, tasks, T#task{status = uncertain}),
    ?assertEqual(Before, sql(H, "SELECT ordinal,xmin::text FROM loom.task_history WHERE instance_id=$1 ORDER BY ordinal", [])),
    ok = loom_store:put(H, tasks, T).

snapshot(H, T) ->
    Parent = self(), Token = make_ref(),
    {Reader, Ref} = spawn_monitor(fun() ->
        loom_store:read_transaction(H, fun() ->
            ?assertEqual({ok, T}, loom_store:get(H, tasks, T#task.id)),
            Parent ! {Token, ready},
            receive {Token, continue} -> ok after 10000 -> error(snapshot_timeout) end,
            ?assertEqual({ok, T}, loom_store:get(H, tasks, T#task.id))
        end)
    end),
    try
        receive {Token, ready} -> ok after 5000 -> error(snapshot_not_started) end,
        New = T#task{execution_history = [replacement]},
        ok = loom_store:put(H, tasks, New),
        Reader ! {Token, continue},
        receive {'DOWN', Ref, process, Reader, Reason} -> ?assertEqual(normal, Reason)
        after 10000 -> error(snapshot_not_finished) end,
        ?assertEqual({ok, New}, loom_store:get(H, tasks, T#task.id)),
        ok = loom_store:put(H, tasks, T)
    after exit(Reader, kill), demonitor(Ref, [flush]) end.

post_commit_failure(H) ->
    Marker = #capacity_control{id = <<"post-commit">>, data = #{accepted => true}},
    ?assertEqual({error, #{schema_version => 1, code => unavailable, durability => unknown}},
        loom_api:command(fun() ->
            ok = loom_store:put(H, capacity_controls, Marker),
            %% A later sync/read can fail after the durable receipt exists.
            error({postgres, postgres_unavailable})
        end)),
    ?assertEqual({ok, Marker}, loom_store:get(H, capacity_controls, Marker#capacity_control.id)).

combined_attempt(H) ->
    {ok, E} = loom_store:get(H, executions, <<"4">>),
    R = maps:get(operation_result, E#execution.result),
    %% Three individually bounded public payloads plus retained accounting.
    Intent = (maps:without([output, outcome], R))#{operation => <<"fixture">>, operation_version => <<"1">>,
        effect => read_only, deadline_unix_ms => erlang:system_time(millisecond) + 60000,
        input => binary:copy(<<"i">>, 1048000), max_output_bytes => 1048576},
    Proof = R#{outcome => safely_retryable, receipt_ref => <<"retry-proof">>},
    ?assertMatch({ok, _}, loom_protocol:validate(operation, Intent)),
    ?assertMatch({ok, _}, loom_protocol:validate_result(Intent, Proof)),
    Combined = E#execution{status = superseded, result = #{intent => Intent,
        operation_result => Proof, retry => #{certificate => Proof, command_id => <<"retry">>},
        budget_corrections => [#{usage_microunits => N, receipt_ref => integer_to_binary(N),
            reason => binary:copy(<<"r">>, 512)} || N <- lists:seq(1, 32)]}},
    ?assertEqual({error, invalid_store_value}, loom_pg_codec:encode(Combined)),
    ok = loom_store:put(H, executions, Combined),
    ?assertEqual({ok, Combined}, loom_store:get(H, executions, <<"4">>)),
    ?assert(lists:member(Combined, loom_store:workflow_records(H, executions, <<"w">>))),
    ?assertError({postgres, invalid_store_encoding}, loom_store:transaction(H, fun() ->
        {ok, _} = q(H, "DELETE FROM loom.attempt_fields WHERE instance_id=$1 AND attempt_id=$2", [<<"4">>]),
        loom_store:get(H, executions, <<"4">>)
    end)),
    {E, Combined}.

inline_attempt(H, E) ->
    %% Returning to an inline result removes obsolete child fields atomically.
    ok = loom_store:put(H, executions, E),
    ?assertEqual({ok, E}, loom_store:get(H, executions, <<"4">>)),
    ?assertEqual([{0}], sql(H, "SELECT count(*) FROM loom.attempt_fields WHERE instance_id=$1", [])).

inline(H) ->
    P = #project{id = <<"inline">>, planning_context = #{workflow => #{commands => #{<<0,255>> => #{reply => old}, <<"loom.pg.collection">> => #{reply => reserved_name}}}}},
    T = #task{id = <<"inline-task">>, project_id = P#project.id, execution_history = [#{output => old}]},
    ok = loom_store:put(H, projects, P), ok = loom_store:put(H, tasks, T),
    %% Emulate pre-v7 storage without changing migration history or schema.
    loom_store:transaction(H, fun() ->
        {ok, 1} = q(H, "UPDATE loom.workflows SET payload=$2 WHERE instance_id=$1 AND workflow_id=$3", [loom_pg_records:encode(P), P#project.id]),
        {ok, 1} = q(H, "UPDATE loom.tasks SET payload=$2 WHERE instance_id=$1 AND task_id=$3", [loom_pg_records:encode(T), T#task.id]),
        {ok, _} = q(H, "DELETE FROM loom.task_history WHERE instance_id=$1 AND task_id=$2", [T#task.id]),
        {ok, _} = q(H, "DELETE FROM loom.workflow_commands WHERE instance_id=$1 AND workflow_id=$2", [P#project.id])
    end),
    ?assertEqual({ok, P}, loom_store:get(H, projects, P#project.id)),
    ?assertEqual({ok, T}, loom_store:get(H, tasks, T#task.id)),
    ok = loom_store:put(H, projects, P), ok = loom_store:put(H, tasks, T),
    ?assertEqual({ok, P}, loom_store:get(H, projects, P#project.id)),
    ?assertEqual({ok, T}, loom_store:get(H, tasks, T#task.id)).

isolation(Pool, P, T) ->
    {ok, Other} = loom_store_pg:open(<<"collections-other">>, Pool),
    try
        OtherP = P#project{planning_context = #{workflow => #{commands => #{<<"1">> => other}}}},
        OtherT = T#task{execution_history = [other]},
        ok = loom_store:put(Other, projects, OtherP), ok = loom_store:put(Other, tasks, OtherT),
        ?assertEqual({ok, OtherP}, loom_store:get(Other, projects, P#project.id)),
        ?assertEqual({ok, OtherT}, loom_store:get(Other, tasks, T#task.id))
    after close(Other) end.

corruption(H, T) ->
    ?assertError({postgres, invalid_store_encoding}, loom_store:transaction(H, fun() ->
        {ok, 1} = q(H, "DELETE FROM loom.task_history WHERE instance_id=$1 AND task_id=$2 AND ordinal=2", [T#task.id]),
        loom_store:get(H, tasks, T#task.id)
    end)),
    ?assertError({postgres, invalid_store_encoding}, loom_store:transaction(H, fun() ->
        {ok, 1} = q(H, "DELETE FROM loom.workflow_commands WHERE instance_id=$1 AND workflow_id=$2 AND command_id=$3", [<<"w">>, <<"1">>]),
        loom_store:get(H, projects, <<"w">>)
    end)),
    %% Invalid version fails closed; no placeholder reaches engine consumers.
    ?assertError({postgres, invalid_store_encoding}, loom_store:transaction(H, fun() ->
        Broken = T#task{execution_history = {<<"loom.pg.collection">>, <<"history-v999">>, 4}},
        {ok, 1} = q(H, "UPDATE loom.tasks SET payload=$2 WHERE instance_id=$1 AND task_id=$3", [loom_pg_records:encode(Broken), T#task.id]),
        loom_store:get(H, tasks, T#task.id)
    end)).

cleanup(H, T) ->
    ok = loom_store:put(H, tasks, T#task{execution_history = [last]}),
    ?assertEqual([{1}], sql(H, "SELECT count(*) FROM loom.task_history WHERE instance_id=$1 AND task_id=$2", [T#task.id])),
    [ok = loom_store:delete(H, executions, integer_to_binary(N)) || N <- lists:seq(1, 4)],
    ok = loom_store:delete(H, tasks, T#task.id),
    ?assertEqual([{0}], sql(H, "SELECT count(*) FROM loom.task_history WHERE instance_id=$1 AND task_id=$2", [T#task.id])),
    [ok = loom_store:delete(H, events, E#event.id) || E <- loom_store:list_events(H, <<"w">>)],
    ok = loom_store:delete(H, projects, <<"w">>),
    ?assertEqual([{0}], sql(H, "SELECT count(*) FROM loom.workflow_commands WHERE instance_id=$1 AND workflow_id=$2", [<<"w">>])).

q(H = {loom_store_pg, #{instance := I}}, SQL, Args) -> loom_pg_tx:query(H, SQL, [I | Args]).
sql(H, SQL, Args) -> loom_store:read_transaction(H, fun() -> {ok, _, Rows} = q(H, SQL, Args), Rows end).
close(H = {loom_store_pg, #{owner := P}}) ->
    Ref = monitor(process, P), loom_store_pg:close(H),
    receive {'DOWN', Ref, process, P, _} -> ok after 5000 -> error(owner_survived) end.
