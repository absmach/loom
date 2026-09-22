-module(loom_measurements_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("loom_store/include/loom_store.hrl").
-export([execute/2, authorize/4, redact/2]).

report_lifecycle_test_() -> {timeout, loom_pg_test_instance:timeout(40), fun() -> each_store(fun(Storage) ->
    with_instance(Storage, true, fun(I, Policy, _) ->
        {Id, W, Callback, Attempt} = submit(I),
        Report = report(12),
        ?assertMatch({error, #{code := forbidden}}, Callback(Report)),
        ?assertMatch({ok, #{duplicate := false}}, send_report(W, Report)),
        ?assertMatch({ok, #{duplicate := true}}, send_report(W, Report)),
        {ok, Before} = totals(I, Id),
        ?assertMatch([#{reported_value := 12, total_value := null, pending_count := 1}], maps:get(metrics, Before)),
        W ! {burst, self()}, receive burst_done -> ok after loom_pg_test_instance:timeout(10000) -> error(burst_timeout) end,
        {ok, Activity} = loom_query:activity(I, context(), (attempt_query(Id, Attempt))#{after_sequence => 0, limit => 64}),
        ?assertEqual(1024, maps:get(next_cursor, Activity)),
        ?assertEqual(64, length(maps:get(entries, Activity))),
        ?assertMatch(#{status := reported, counters := [#{value := 12}]}, measurement(I, Id, Attempt)),
        ets:insert(Policy, {report_measurements, deny}),
        ?assertMatch({error, #{code := forbidden}}, send_report(W, Report)),
        ets:delete(Policy, report_measurements),
        W ! {finish, completed}, await(I, Id, waiting_for_approval),
        {ok, Final} = totals(I, Id),
        ?assertMatch(#{total_attempts := 2, metrics := [#{total_value := 12, reported_count := 1, not_applicable_count := 1}]}, Final),
        ets:insert(Policy, {read, deny}),
        ?assertMatch({error, #{code := forbidden}}, totals(I, Id)),
        ?assertMatch({error, #{code := forbidden}}, loom_query:attempt(I, context(), attempt_query(Id, Attempt))),
        ets:delete(Policy, read),
        Foreign = (context())#{scope => #{application => <<"test">>, tenant => <<"other">>, resource => <<"r">>}},
        ?assertMatch({error, #{code := not_found}}, loom_query:measurements(I, Foreign, query(Id)))
    end)
end) end}.

conflict_and_disabled_capture_test_() -> {timeout, 30, fun() -> each_store(fun(Storage) ->
    with_instance(Storage, false, fun(I, _, _) ->
        {Id, W, _, Attempt} = submit(I),
        ZeroReport = (report(0))#{counters => [counter(0), #{name => <<"output_tokens">>, unit => <<"tokens">>, value => 1}]},
        ?assertMatch({ok, _}, send_report(W, ZeroReport)),
        ?assertMatch({ok, #{duplicate := true}}, send_report(W, ZeroReport#{counters => lists:reverse(maps:get(counters, ZeroReport))})),
        ?assertMatch({error, #{code := invalid_measurements}}, send_report(W, report(-1))),
        ?assertMatch({error, #{code := invalid_measurements}}, send_report(W, (report(0))#{counters => [counter(0), counter(1)]})),
        ?assertMatch({error, #{code := invalid_measurements}}, send_report(W, (report(0))#{status => unknown})),
        {ok, #{metrics := [Zero]}} = totals(I, Id),
        ?assertEqual(0, maps:get(reported_value, Zero)),
        ?assertMatch({error, #{code := measurement_conflict}}, send_report(W, report(1))),
        ?assertMatch({error, #{code := measurement_conflict}}, send_report(W, report(0))),
        ?assertMatch(#{status := conflict, counters := []}, measurement(I, Id, Attempt)),
        W ! {finish, failed}, await(I, Id, failed),
        {ok, #{metrics := [Row]}} = totals(I, Id),
        ?assertMatch(#{total_value := null, reported_value := null, conflict_count := 1}, Row)
    end)
end) end}.

all_attempts_and_limits_test_() -> {timeout, 30, fun() -> each_store(fun(Storage) ->
    with_instance(Storage, false, fun(I, _, _) ->
        {Id, W, _, Attempt} = submit(I),
        ?assertMatch({ok, _}, send_report(W, report(1))), W ! {finish, completed},
        await(I, Id, waiting_for_approval),
        Store = loom_services:store(loom_instance:options(I)),
        {ok, Original} = loom_store:get(Store, executions, Attempt),
        %% More than the five attempts carried by a step snapshot, including
        %% failed and superseded attempts. Scope uses the native attempt index.
        lists:foreach(fun(N) ->
            Key = <<"prior-", (integer_to_binary(N))/binary>>,
            E = Original#execution{id = Key, status = case N rem 2 of 0 -> failed; _ -> superseded end},
            ok = loom_store:put(Store, executions, E),
            ok = loom_store:put(Store, activity, #activity{id = Key, data = #{measurement => report(2)}})
        end, lists:seq(1, 8)),
        {ok, #{total_attempts := 10, metrics := [Row]}} = totals(I, Id),
        ?assertMatch(#{total_value := 17, reported_count := 9}, Row),
        ?assertMatch({ok, #{status := query_limit_exceeded}}, loom_query:measurements(I, context(), (query(Id))#{attempt_scan_limit => 5})),
        ?assertMatch({error, #{code := invalid_input}}, loom_query:measurements(I, context(), (query(Id))#{metrics => [metric(), metric()]})),
        Missing = metric(),
        {ok, #{metrics := [Unknown]}} = loom_query:measurements(I, context(), (query(Id))#{metrics => [Missing#{unit => <<"bytes">>}]}),
        ?assertMatch(#{reported_value := null, total_value := null, unknown_count := 9}, Unknown),
        ok = loom_store:put(Store, activity, #activity{id = <<"prior-1">>, data = #{measurement => report(9007199254740991)}}),
        ?assertMatch({ok, #{status := amount_limit_exceeded}}, totals(I, Id)),
        ok = loom_store:delete(Store, activity, <<"prior-1">>),
        {ok, #{metrics := [Partial]}} = totals(I, Id),
        ?assertMatch(#{reported_value := 15, total_value := null, unknown_count := 1}, Partial)
    end)
end) end}.

restart_test_() -> {timeout, 30, fun() -> with_mnesia(fun() ->
    with_instance(mnesia, false, fun(I, _, Options) ->
        {Id, W, _, Attempt} = submit(I),
        ?assertMatch({ok, _}, send_report(W, report(123))),
        Command = (attempt_query(Id, Attempt))#{command_id => <<"retained">>, expected_revision => 0,
            reason => <<"Final report before restart">>, measurements => report(125), attribution => attribution()},
        {ok, Receipt} = loom_control:report_attempt(I, context(), Command),
        {ok, Before} = loom_query:attempt(I, context(), attempt_query(Id, Attempt)),
        stop(I), application:stop(mnesia),
        {ok, Restarted} = loom_pg_test_instance:start_link(Options), unlink(Restarted),
        try
            await(Restarted, Id, suspended),
            ?assertMatch(#{status := reported, counters := [#{value := 125}]}, measurement(Restarted, Id, Attempt)),
            ?assertMatch({ok, #{metrics := [#{reported_value := 125, total_value := null, pending_count := 1}]}}, totals(Restarted, Id)),
            {ok, After} = loom_query:attempt(Restarted, context(), attempt_query(Id, Attempt)),
            ?assertEqual(maps:get(attempt_report, Before), maps:get(attempt_report, After)),
            ?assertEqual({ok, Receipt#{duplicate => true}}, loom_control:report_attempt(Restarted, context(), Command))
        after stop(Restarted) end
    end)
end) end}.

redactor_report_test_() -> {timeout, 30, fun() -> each_store(fun(Storage) ->
    with_instance(Storage, true, fun(I, _, _) ->
        {Id, W, _, Attempt} = submit(I),
        W ! {redactor_report, self()},
        receive redactor_done -> ok after 5000 -> error(redactor_timeout) end,
        ?assertMatch(#{status := reported, counters := [#{value := 12}]}, measurement(I, Id, Attempt)),
        W ! {finish, completed}, await(I, Id, waiting_for_approval),
        ?assertMatch({ok, #{metrics := [#{total_value := 12}]}}, totals(I, Id))
    end)
end) end}.


host_reports_test_() -> {timeout, loom_pg_test_instance:timeout(40), fun() -> each_store(fun(Storage) ->
    with_instance(Storage, true, fun(I, Policy, _) ->
        {Id, W, _, A} = submit(I),
        ?assertMatch({ok, _}, send_report(W, report(12))),
        Base = (attempt_query(Id, A))#{command_id => <<"model">>, expected_revision => 0,
            reason => <<"Host model identity">>, attribution => attribution()},
        ?assertMatch({ok, #{revision := 1}}, loom_control:report_attempt(I, context(), Base)),
        %% Attribution is independent of both rolling capture and legacy counters.
        W ! {burst, self()}, receive burst_done -> ok after loom_pg_test_instance:timeout(10000) -> error(burst_timeout) end,
        ?assertMatch({ok, #{duplicate := true}}, send_report(W, report(12))),
        W ! {finish, failed}, await(I, Id, failed),
        Late = (maps:remove(attribution, Base))#{command_id => <<"late">>, expected_revision => 1,
            reason => <<"Final host usage">>, measurements => report(20)},
        ?assertMatch({ok, #{revision := 2, duplicate := false}}, loom_control:report_attempt(I, context(), Late)),
        Correct = Late#{command_id => <<"correct">>, expected_revision => 2, reason => <<"Corrected duplicate tokens">>, measurements => report(15)},
        {ok, Receipt} = loom_control:report_attempt(I, context(), Correct),
        ?assertEqual({ok, Receipt#{duplicate => true}}, loom_control:report_attempt(I, context(), Correct)),
        ?assertMatch({ok, #{revision := 2, duplicate := true}}, loom_control:report_attempt(I, context(), Late)),
        ?assertMatch({error, #{code := command_conflict}}, loom_control:report_attempt(I, context(), Correct#{measurements => report(16)})),
        ?assertMatch({error, #{code := stale_revision}}, loom_control:report_attempt(I, context(), Correct#{command_id => <<"stale">>})),
        ?assertMatch({ok, #{metrics := [#{total_value := 15, reported_count := 1}]}}, totals(I, Id)),
        {ok, Evidence} = loom_query:attempt(I, context(), attempt_query(Id, A)),
        ?assertEqual(failed, maps:get(status, Evidence)),
        #{revision := 3, attribution := Attribution, history := [_, H2, H3]} = maps:get(attempt_report, Evidence),
        ?assertEqual(attribution(), Attribution),
        ?assertMatch(#{previous_measurements := #{counters := [#{value := 12}]}, actor_id := <<"operator">>}, H2),
        ?assertMatch(#{previous_measurements := #{counters := [#{value := 20}]}}, H3),
        ets:insert(Policy, {report_attempt, deny}),
        ?assertMatch({error, #{code := forbidden}}, loom_control:report_attempt(I, context(), Correct)),
        ets:delete(Policy, report_attempt),
        Foreign = (context())#{scope => #{application => <<"test">>, tenant => <<"other">>, resource => <<"r">>}},
        ?assertMatch({error, #{code := not_found}}, loom_control:report_attempt(I, Foreign, Correct)),
        ?assertMatch({error, #{code := not_found}}, loom_control:report_attempt(I, context(), Correct#{step_id => <<"review">>})),
        ?assertMatch({error, #{code := not_found}}, loom_control:report_attempt(I, context(), Correct#{attempt_id => <<"missing">>})),
        ets:insert(Policy, {read, deny}),
        ?assertMatch({error, #{code := forbidden}}, loom_query:attempt(I, context(), attempt_query(Id, A))),
        ets:delete(Policy, read),
        %% Exact-attempt deletion expires the audit and its command receipts.
        Store = loom_services:store(loom_instance:options(I)),
        ok = loom_store:delete(Store, activity, A), ok = loom_store:delete(Store, executions, A),
        ?assertMatch({error, #{code := not_found}}, loom_control:report_attempt(I, context(), Correct))
    end)
end) end}.

host_report_races_and_bounds_test_() -> {timeout, 40, fun() -> each_store(fun(Storage) ->
    with_instance(Storage, false, fun(I, _, _) ->
        {Id, W, _, A} = submit(I), Parent = self(),
        Base = (attempt_query(Id, A))#{command_id => <<"first">>, expected_revision => 0,
            reason => <<"Host usage">>, measurements => report(7)},
        lists:foreach(fun(N) -> spawn(fun() -> Parent ! {race, loom_control:report_attempt(I, context(),
            Base#{command_id => integer_to_binary(N)})} end) end, lists:seq(1, 8)),
        Results = [receive {race, R} -> R after 10000 -> error(race_timeout) end || _ <- lists:seq(1, 8)],
        ?assertEqual(1, length([ok || {ok, _} <- Results])),
        ?assertEqual(7, length([ok || {error, #{code := stale_revision}} <- Results])),
        ?assertMatch({error, #{code := report_revision_required}}, send_report(W, report(100))),
        ?assertMatch(#{counters := [#{value := 7}]}, measurement(I, Id, A)),
        Invalid = [Base#{reason => <<" ">>}, maps:remove(measurements, Base),
            Base#{measurements => report(-1)}, Base#{measurements => (report(1))#{counters => [counter(1),counter(1)]}},
            Base#{attribution => #{status => reported, identities => []}},
            Base#{attribution => #{status => unknown, identities => maps:get(identities, attribution())}},
            Base#{attribution => #{status => reported, identities => [#{kind => <<"model">>, name => <<" ">>}]}}],
        lists:foreach(fun(C) -> ?assertMatch({error, #{code := invalid_input}}, loom_control:report_attempt(I, context(), C)) end, Invalid),
        lists:foreach(fun(N) -> ?assertMatch({ok, _}, loom_control:report_attempt(I, context(), Base#{
            command_id => <<"revision-", (integer_to_binary(N))/binary>>, expected_revision => N-1})) end, lists:seq(2, 32)),
        ?assertMatch({error, #{code := report_limit_exceeded}}, loom_control:report_attempt(I, context(), Base#{expected_revision => 32})),
        W ! {finish, completed}, await(I, Id, waiting_for_approval),
        ?assertMatch({ok, #{metrics := [#{total_value := 7}]}}, totals(I, Id))
    end)
end) end}.

attribution() -> #{status => reported, identities => [#{kind => <<"model">>, name => <<"arbitrary-model">>, source => <<"host-agent">>}]}.

execute(Envelope, Options) ->
    Report = maps:get(loom_measurements, Options),
    Outcome = case maps:get(operation, Envelope) of
        <<"fixture.review">> -> Report(#{schema_version => 1, status => not_applicable, counters => []}), completed;
        _ ->
            maps:get(owner, Options) ! {started, maps:get(workflow_id, Envelope), self(), Report, maps:get(attempt_id, Envelope)},
            loop(Report, maps:get(loom_activity, Options, undefined))
    end,
    (maps:with([schema_version, instance_id, scope, workflow_id, task_id, attempt_id, operation_id, generation, input_digest], Envelope))#{outcome => Outcome, output => #{}}.
loop(Report, Emit) -> receive
    {report, From, Value} -> From ! {reported, Report(Value)}, loop(Report, Emit);
    {burst, From} -> [Emit(#{schema_version => 1, kind => log, level => info, text => <<"fixture">>}) || _ <- lists:seq(1, 1025)], From ! burst_done, loop(Report, Emit);
    {redactor_report, From} ->
        put(test_reporter, Report),
        {ok, _} = Emit(#{schema_version => 1, kind => log, level => info, text => <<"report from redactor">>}),
        erase(test_reporter), From ! redactor_done, loop(Report, Emit);
    {finish, Outcome} -> Outcome
end.
authorize(Action, _, _, #{policy := Policy}) -> case ets:member(Policy, Action) of true -> deny; false -> allow end.
redact(#{text := <<"report from redactor">>} = Record, _) ->
    Report = get(test_reporter), {ok, _} = Report(report(12)), {ok, Record};
redact(Record, _) -> {ok, Record}.
counter(N) -> (metric())#{value => N}.
metric() -> #{name => <<"input_tokens">>, unit => <<"tokens">>}.
report(N) -> #{schema_version => 1, status => reported, counters => [counter(N)]}.
context() -> #{schema_version => 1, scope => #{application => <<"test">>, tenant => <<"t">>, resource => <<"r">>}, actor => #{id => <<"operator">>, authority_ref => <<"grant">>}}.
query(Id) -> #{schema_version => 1, workflow_id => Id, metrics => [metric()]}.
totals(I, Id) -> loom_query:measurements(I, context(), query(Id)).
attempt_query(Id, A) -> #{schema_version => 1, workflow_id => Id, step_id => <<"draft">>, attempt_id => A}.
measurement(I, Id, A) -> {ok, E} = loom_query:attempt(I, context(), attempt_query(Id, A)), maps:get(measurements, E).
send_report(W, R) -> W ! {report, self(), R}, receive {reported, Result} -> Result after 5000 -> error(report_timeout) end.
submit(I) ->
    {ok, [D]} = file:consult("test/fixtures/embedded_workflow.term"),
    {ok, #{workflow_id := Id}} = loom_control:submit(I, context(), loom_pg_test_instance:burst_command(#{schema_version => 1, command_id => <<"test">>, host_run_id => <<"test">>, definition => D, input => #{}})),
    receive {started, Id, W, Callback, A} -> {Id, W, Callback, A} after 5000 -> error(start_timeout) end.
await(I, Id, Status) -> await(I, Id, Status, 500).
await(_, _, _, 0) -> error(await_timeout);
await(I, Id, Status, N) -> case loom_query:get(I, context(), #{schema_version => 1, workflow_id => Id}) of
    {ok, #{status := Status}} -> ok; _ -> timer:sleep(10), await(I, Id, Status, N-1) end.
with_instance(Storage, Capture, Fun) ->
    Policy = ets:new(measurements_policy, [public, set]),
    Entry = #{module => ?MODULE, options => #{owner => self()}, effect => read_only},
    Base = #{id => <<"measurements-", (integer_to_binary(erlang:unique_integer([positive, monotonic])))/binary>>, storage => Storage,
        authorization => #{module => ?MODULE, options => #{policy => Policy}},
        operations => #{{<<"fixture.draft">>, <<"1">>} => Entry, {<<"fixture.review">>, <<"1">>} => Entry}},
    Options = case Capture of true -> Base#{activity => #{module => ?MODULE, options => #{}}}; false -> Base end,
    {ok, I} = loom_pg_test_instance:start_link(Options), unlink(I),
    try Fun(I, Policy, Options) after stop(I), ets:delete(Policy) end.
stop(I) -> case is_process_alive(I) of true -> gen_server:stop(I, shutdown, 10000); false -> ok end.
each_store(Fun) -> Fun(ets), with_mnesia(fun() -> Fun(mnesia) end).
with_mnesia(Fun) ->
    Old = application:get_env(mnesia, dir),
    WasRunning = lists:keymember(mnesia, 1, application:which_applications()),
    application:stop(mnesia),
    Dir = "/tmp/loom-measurements-" ++ integer_to_list(erlang:system_time(nanosecond)),
    filelib:ensure_dir(filename:join(Dir, ".keep")), application:set_env(mnesia, dir, Dir),
    try Fun() after
        application:stop(mnesia),
        case Old of {ok, V} -> application:set_env(mnesia, dir, V); undefined -> application:unset_env(mnesia, dir) end,
        case WasRunning of true -> application:ensure_all_started(mnesia); false -> ok end,
        file:del_dir_r(Dir)
    end.
