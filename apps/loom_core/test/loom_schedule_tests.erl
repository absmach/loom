%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

-module(loom_schedule_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("loom_store/include/loom_store.hrl").
-export([authorize/4, execute/2]).

time_policy_test() ->
    Base = #{next_due => 1000, template => #{interval_ms => 1000, misfire => coalesce, misfire_grace_ms => 100}},
    ?assertEqual(not_due, loom_schedule_time:due(Base, 999)),
    ?assertMatch(#{scheduled_for_unix_ms := 4000, missed_count := 3, status := pending, next_due := 5000},
        loom_schedule_time:due(Base, 4999)),
    Skip = Base#{template => (maps:get(template, Base))#{misfire => skip}},
    ?assertMatch(#{status := skipped, missed_count := 4}, loom_schedule_time:due(Skip, 4101)),
    ?assertMatch(#{status := pending, missed_count := 3}, loom_schedule_time:due(Skip, 4100)),
    ?assertEqual(not_due, loom_schedule_time:due(Base#{next_due => 5000}, 4999)),
    ?assertMatch(#{next_due := null}, loom_schedule_time:due(Base#{next_due => 9007199254740991}, 9007199254740991)).

validation_test() ->
    C = create(<<"schema">>, false),
    ?assertMatch({ok, _}, loom_protocol:validate(create_schedule, C)),
    lists:foreach(fun(Bad) -> ?assertMatch({error, _}, loom_protocol:validate(create_schedule, Bad)) end,
        [C#{timezone => <<"Europe/Paris">>}, C#{interval_ms => 999}, C#{misfire => all},
         C#{misfire_grace_ms => maps:get(interval_ms, C)}, C#{reason => <<"   ">>}, C#{extra => true},
         C#{definition => (definition())#{steps => []}}]).

receipts_and_scope_test_() -> {timeout, 30, fun() -> each(fun(I, T) ->
    C = create(<<"scope">>, false),
    {ok, R} = loom_control:create_schedule(I, context(), C),
    ?assertEqual({ok, R}, loom_control:create_schedule(I, context(), C)),
    ?assertMatch({error, #{code := idempotency_conflict}}, loom_control:create_schedule(I, context(), C#{reason => <<"different">>})),
    ?assertEqual({ok, R}, receipt(I, context(), maps:get(command_id, C))),
    Other = (context())#{actor => #{id => <<"other">>, authority_ref => <<"grant">>}},
    ?assertMatch({error, #{code := forbidden}}, loom_control:create_schedule(I, Other, C)),
    ?assertMatch({error, #{code := not_found}}, receipt(I, Other, maps:get(command_id, C))),
    Foreign = (context())#{scope => (maps:get(scope, context()))#{resource => <<"elsewhere">>}},
    ?assertMatch({error, #{code := not_found}}, get(I, Foreign, <<"scope">>)),
    {ok, Snapshot} = get(I, context(), <<"scope">>),
    ?assertNot(maps:is_key(context, Snapshot)), ?assertNot(maps:is_key(input, Snapshot)),
    {ok, #{schedules := [_]}} = list(I, context()),
    {ok, #{schedules := []}} = list(I, Foreign),
    ets:insert(T, {read_schedule, deny}),
    ?assertMatch({error, #{code := forbidden}}, get(I, context(), <<"scope">>)),
    ?assertMatch({ok, #{schedules := []}}, list(I, context())),
    ets:insert(T, {manage_schedules, deny}),
    ?assertMatch({error, #{code := forbidden}}, loom_control:create_schedule(I, context(), C))
end) end}.

manual_pause_and_replay_test_() -> {timeout, 30, fun() -> each(fun(I, T) ->
    {ok, _} = loom_control:create_schedule(I, context(), create(<<"manual">>, false)),
    Trigger = trigger(<<"manual">>, <<"once">>, 1),
    {ok, Receipt} = loom_control:trigger_schedule(I, context(), Trigger),
    {ok, #{occurrences := [#{status := accepted, workflow_id := Id, kind := manual}]}} = history(I, <<"manual">>),
    ?assertEqual({ok, Receipt}, loom_control:trigger_schedule(I, context(), Trigger)),
    ?assertEqual(1, length(loom_store:list(store(I), projects))),
    ?assertMatch({ok, #{enabled := false, last_sequence := 1}}, get(I, context(), <<"manual">>)),
    {ok, _} = loom_control:set_schedule(I, context(), change(<<"manual">>, <<"enable">>, 1, true)),
    ?assertMatch({error, #{code := stale_revision}}, loom_control:trigger_schedule(I, context(), trigger(<<"manual">>, <<"stale">>, 1))),
    ?assertEqual({ok, Receipt}, loom_control:trigger_schedule(I, context(), Trigger)),
    ?assertEqual(1, length(loom_store:list(store(I), projects))),
    ets:insert(T, {read, deny}),
    ?assertMatch({ok, #{occurrences := [#{workflow_id := null, workflow_withheld := true}]}}, history(I, <<"manual">>)),
    ets:delete(T, read),
    ?assertMatch({ok, #{workflow_id := Id}}, loom_query:get(I, context(), #{schema_version => 1, workflow_id => Id}))
end) end}.

expired_identity_is_private_test_() -> {timeout, 30, fun() -> each(fun(I, T) ->
    {ok, _} = loom_control:create_schedule(I, context(), create(<<"expired">>, false)),
    {ok, _} = loom_control:trigger_schedule(I, context(), trigger(<<"expired">>, <<"once">>, 1)),
    [R=#schedule_occurrence{data=D}]=loom_store:list(store(I),schedule_occurrences),
    Original=maps:get(workflow_id,D),
    loom_store:put(store(I),schedule_occurrences,R#schedule_occurrence{data=D#{workflow_id=>null,expired_workflow_id=>Original}}),
    ets:insert(T,{read,deny}),
    {ok,#{occurrences:=[Public]}}=history(I,<<"expired">>),
    ?assertEqual(null,maps:get(workflow_id,Public)),
    ?assertNot(maps:is_key(expired_workflow_id,Public))
end) end}.

current_authority_and_independent_submit_test_() -> {timeout, 30, fun() -> each(fun(I, T) ->
    {ok, _} = loom_control:create_schedule(I, context(), create(<<"auth">>, false)),
    ets:insert(T, {trigger_schedule, deny}),
    ?assertMatch({error, #{code := forbidden}}, loom_control:trigger_schedule(I, context(), trigger(<<"auth">>, <<"denied">>, 1))),
    ?assertEqual([], loom_store:list(store(I), schedule_occurrences)),
    ets:delete(T, trigger_schedule), ets:insert(T, {submit, deny}),
    {ok, _} = loom_control:trigger_schedule(I, context(), trigger(<<"auth">>, <<"blocked">>, 1)),
    ?assertMatch({ok, #{occurrences := [#{status := blocked, reason := forbidden, workflow_id := null}]}}, history(I, <<"auth">>)),
    ?assertEqual([], loom_store:list(store(I), projects)),
    ets:delete(T, submit),
    ?assertMatch({ok, #{occurrences := [#{status := blocked}]}}, history(I, <<"auth">>)),
    ?assertEqual([], loom_store:list(store(I), projects))
end) end}.

automatic_coalescing_and_pause_test_() -> {timeout, 30, fun() -> each(fun(I, _) ->
    C = (create(<<"automatic">>, true))#{start_at_unix_ms => erlang:system_time(millisecond) - 180001,
        interval_ms => 60000},
    {ok, _} = loom_control:create_schedule(I, context(), C),
    await(fun() -> length(loom_store:list(store(I), projects)) =:= 1 end),
    await(fun() -> case history(I, <<"automatic">>) of {ok, #{occurrences := [#{status := accepted}]}} -> true; _ -> false end end),
    {ok, #{occurrences := [#{kind := scheduled, status := accepted, missed_count := 3}]}} = history(I, <<"automatic">>),
    {ok, _} = loom_control:set_schedule(I, context(), change(<<"automatic">>, <<"pause">>, 1, false)),
    Owner = loom_instance:service(I, loom_instance_recovery), Owner ! retry_schedules,
    ok = gen_server:call(Owner, ready),
    ?assertEqual(1, length(loom_store:list(store(I), projects))),
    ?assertMatch({ok, #{enabled := false, revision := 2}}, get(I, context(), <<"automatic">>))
end) end}.

skip_and_revoked_owner_test_() -> {timeout, 30, fun() -> each(fun(I, T) ->
    Past = erlang:system_time(millisecond) - 180100,
    C = (create(<<"skip">>, true))#{start_at_unix_ms => Past, interval_ms => 60000,
        misfire => skip, misfire_grace_ms => 0},
    {ok, _} = loom_control:create_schedule(I, context(), C),
    ets:insert(T, {run_schedule, deny}),
    D = (create(<<"revoked">>, true))#{start_at_unix_ms => Past, interval_ms => 60000},
    {ok, _} = loom_control:create_schedule(I, context(), D),
    await(fun() -> length(loom_store:list(store(I), schedule_occurrences)) =:= 2 end),
    ?assertMatch({ok, #{occurrences := [#{status := skipped, missed_count := 4}]}}, history(I, <<"skip">>)),
    await(fun() -> case history(I, <<"revoked">>) of {ok, #{occurrences := [#{status := blocked}]}} -> true; _ -> false end end),
    ?assertMatch({ok, #{occurrences := [#{status := blocked, reason := forbidden}]}}, history(I, <<"revoked">>)),
    ?assertEqual([], loom_store:list(store(I), projects))
end) end}.

competing_revisions_test_() -> {timeout, 30, fun() -> each(fun(I, _) ->
    {ok, _} = loom_control:create_schedule(I, context(), create(<<"race">>, false)), Parent = self(),
    [spawn(fun() -> Parent ! {changed, loom_control:set_schedule(I, context(),
        change(<<"race">>, integer_to_binary(N), 1, true))} end) || N <- lists:seq(1, 8)],
    Results = [receive {changed, R} -> R after 3000 -> error(timeout) end || _ <- lists:seq(1, 8)],
    ?assertEqual(1, length([ok || {ok, _} <- Results])),
    ?assertEqual(7, length([ok || {error, #{code := stale_revision}} <- Results]))
end) end}.

pending_intent_survives_owner_loss_test_() -> {timeout, 30, fun() -> each(fun(I, T) ->
    {ok, _} = loom_control:create_schedule(I, context(), create(<<"recover">>, false)),
    Parent = self(), ets:insert(T, {submit, {pause, Parent}}),
    Cmd = trigger(<<"recover">>, <<"durable-trigger">>, 1),
    spawn(fun() -> Parent ! {lost_caller, catch loom_control:trigger_schedule(I, context(), Cmd)} end),
    Owner = receive {authorizing, Pid} -> Pid after 3000 -> error(timeout) end,
    ?assertMatch({ok, #{occurrences := [#{status := pending}]}}, history(I, <<"recover">>)),
    ?assertEqual([], loom_store:list(store(I), projects)),
    ets:delete(T, submit), exit(Owner, kill),
    receive {lost_caller, _} -> ok after 3000 -> error(timeout) end,
    await(fun() -> case history(I, <<"recover">>) of {ok, #{occurrences := [#{status := accepted}]}} -> true; _ -> false end end),
    {ok, Saved} = receipt(I, context(), <<"durable-trigger">>),
    ?assertEqual({ok, Saved}, loom_control:trigger_schedule(I, context(), Cmd)),
    ?assertEqual(1, length(loom_store:list(store(I), projects)))
end) end}.

accepted_workflow_recovers_missing_occurrence_ack_test_() -> {timeout, 30, fun() -> each(fun(I, T) ->
    {ok, _} = loom_control:create_schedule(I, context(), create(<<"ack">>, false)),
    {ok, _} = loom_control:trigger_schedule(I, context(), trigger(<<"ack">>, <<"trigger-ack">>, 1)),
    [P] = loom_store:list(store(I), projects),
    await(fun() -> case loom_store:get(store(I), projects, P#project.id) of {ok, #project{status = completed}} -> true; _ -> false end end),
    Store = store(I), Key = {maps:get(scope, context()), <<"ack">>},
    %% Model the exact committed state between workflow creation and receipt ack.
    loom_store:transaction(Store, fun() ->
        {ok, #workflow_schedule{data = S} = R} = loom_store:get(Store, workflow_schedules, Key),
        {ok, #schedule_occurrence{data = O} = R2} = loom_store:get(Store, schedule_occurrences, {Key, 1}),
        ok = loom_store:put(Store, workflow_schedules, R#workflow_schedule{data = S#{pending => 1}}),
        ok = loom_store:put(Store, schedule_occurrences, R2#schedule_occurrence{data = O#{status => pending, workflow_id => null}})
    end),
    Before = loom_store:list(Store, executions),
    ets:insert(T, {submit, deny}), ets:insert(T, {trigger_schedule, deny}),
    Owner = loom_instance:service(I, loom_instance_recovery), exit(Owner, kill),
    await(fun() -> case history(I, <<"ack">>) of {ok, #{occurrences := [#{status := accepted}]}} -> true; _ -> false end end),
    ?assertEqual(Before, loom_store:list(Store, executions)),
    ?assertEqual(1, length(loom_store:list(Store, projects)))
end) end}.

cron_calendar_roundtrip_test_() -> {timeout, 30, fun() -> each(fun(I, _) ->
    C = (maps:remove(interval_ms, create(<<"calendar">>, false)))#{cron => <<"0 */2 * * *">>},
    {ok, Receipt} = loom_control:create_schedule(I, context(), C),
    ?assertEqual({ok, Receipt}, loom_control:create_schedule(I, context(), C)),
    {ok, Snapshot} = get(I, context(), <<"calendar">>),
    ?assertEqual(<<"0 */2 * * *">>, maps:get(cron, Snapshot)),
    ?assertEqual(null, maps:get(interval_ms, Snapshot)),
    ?assertEqual(0, maps:get(next_due_unix_ms, Snapshot) rem 7200000),
    ?assert(maps:get(next_due_unix_ms, Snapshot) >= maps:get(start_at_unix_ms, C)),
    {ok, _} = loom_control:trigger_schedule(I, context(), trigger(<<"calendar">>, <<"cron-trigger">>, 1)),
    await(fun() -> case history(I, <<"calendar">>) of {ok, #{occurrences := [#{status := accepted}]}} -> true; _ -> false end end),
    ?assertMatch({error, #{code := invalid_input}}, loom_control:create_schedule(I, context(), C#{interval_ms => 60000}))
end) end}.

%% Deterministic operations, no provider calls.
execute(E, _) -> maps:merge(maps:with([schema_version, instance_id, scope, workflow_id, task_id,
    attempt_id, operation_id, generation, input_digest], E), #{outcome => completed, output => #{}}).
authorize(Action, _, _, #{table := T}) ->
    case ets:lookup(T, Action) of
        [{_, deny}] -> deny;
        [{_, {pause, Owner}}] -> Owner ! {authorizing, self()}, receive continue -> allow after 5000 -> deny end;
        _ -> allow
    end.
context() -> #{schema_version => 1, scope => #{application => <<"schedule">>, tenant => <<"tenant">>, resource => <<"workspace">>},
    actor => #{id => <<"owner">>, authority_ref => <<"grant">>}}.
definition() -> #{schema_version => 1, name => <<"Scheduled fixture">>, definition_version => <<"1">>, policy_version => <<"1">>,
    limits => #{max_steps => 1, max_attempts => 1, max_duration_ms => 60000, max_output_bytes => 1024, max_cost_microunits => 100},
    steps => [#{id => <<"work">>, kind => operation, dependencies => [], operation => <<"fixture">>, operation_version => <<"1">>, input => #{}}]}.
create(Id, Enabled) -> #{schema_version => 1, command_id => <<"create-", Id/binary>>, schedule_id => Id, definition => definition(), input => #{},
    interval_ms => 60000, start_at_unix_ms => erlang:system_time(millisecond) + 3600000, timezone => <<"UTC">>,
    misfire => coalesce, misfire_grace_ms => 1000, enabled => Enabled, reason => <<"Reviewed fixture">>}.
change(Id, Cmd, Rev, Enabled) -> #{schema_version => 1, schedule_id => Id, command_id => Cmd, expected_revision => Rev, enabled => Enabled, reason => <<"Reviewed change">>}.
trigger(Id, Cmd, Rev) -> maps:remove(enabled, change(Id, Cmd, Rev, false)).
get(I, C, Id) -> loom_query:schedule(I, C, #{schema_version => 1, schedule_id => Id}).
list(I, C) -> loom_query:schedules(I, C, #{schema_version => 1, after_id => <<>>, limit => 100}).
history(I, Id) -> loom_query:schedule_history(I, context(), #{schema_version => 1, schedule_id => Id, after_sequence => 0, limit => 100}).
receipt(I, C, Id) -> loom_query:schedule_result(I, C, #{schema_version => 1, command_id => Id}).
store(I) -> loom_services:store(loom_instance:options(I)).
with_instance(Storage, Fun) ->
    T = ets:new(schedule_policy, [public, set]),
    {ok, I} = loom_pg_test_instance:start_link(#{id => <<"schedule-fixture">>, storage => Storage,
        authorization => #{module => ?MODULE, options => #{table => T}},
        operations => #{{<<"fixture">>, <<"1">>} => #{module => ?MODULE, options => #{}, effect => read_only}}}), unlink(I),
    try Fun(I, T) after gen_server:stop(I, shutdown, 10000), ets:delete(T) end.
each(Fun) -> with_instance(ets, Fun), with_postgres(fun() -> with_instance(postgres_test, Fun) end).
with_postgres(Fun) -> loom_pg_test_instance:with_postgres(Fun).

await(Fun) -> await(Fun, 300).
await(_, 0) -> error(timeout);
await(Fun, N) -> case Fun() of true -> ok; false -> timer:sleep(10), await(Fun, N - 1) end.
