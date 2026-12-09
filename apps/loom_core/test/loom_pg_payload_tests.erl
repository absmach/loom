%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Public payload budgets must fit the private rows that retain them. These
%% fixtures use real validators and record builders, not enlarged public limits.
-module(loom_pg_payload_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("loom_store/include/loom_store.hrl").
-export([execute/2, authorize/4]).

accepted_payloads_test_() -> {timeout, 30, fun() ->
    lists:foreach(fun({_Name, Command}) ->
        ?assertMatch({ok, _}, loom_protocol:validate(submission, Command)),
        roundtrip(loom_workflow:build(#{instance_id => <<"payloads">>}, context(), Command))
    end, submissions())
end}.

activity_window_test() -> roundtrip(activity_window()).

codec_bounds_test() ->
    Deep = lists:foldl(fun(_, V) -> [V] end, null, lists:seq(1, 64)),
    roundtrip(Deep),
    ?assertEqual({error, invalid_store_value}, loom_pg_codec:encode([Deep])),
    roundtrip(lists:duplicate(199999, 0)),
    ?assertEqual({error, invalid_store_value}, loom_pg_codec:encode(lists:duplicate(200000, 0))),
    ?assertEqual({error, invalid_store_value}, loom_pg_codec:encode(binary:copy(<<"x">>, 4194304))),
    ?assertEqual({error, invalid_store_encoding}, loom_pg_codec:decode(binary:copy(<<"[">>, 151))).

roundtrip(Value) ->
    {ok, Bytes} = loom_pg_codec:encode(Value),
    ?assert(byte_size(Bytes) =< 4194304),
    ?assertEqual({ok, Value}, loom_pg_codec:decode(Bytes)).

submissions() ->
    Base = submission(<<"base">>, null),
    Deep = Base#{command_id => <<"deep">>, input => nested(23)},
    ?assertMatch({error, #{reason := payload_limit_exceeded}},
        loom_protocol:validate(submission, Deep#{input => nested(24)})),
    Bytes = maximum(submission, fun(N) -> Base#{input => binary:copy(<<"x">>, N)} end, 1048576),
    Nodes = maximum(submission, fun(N) -> Base#{input => lists:duplicate(N, null)} end, 16384),
    Step = maximum(submission, fun(N) ->
        D = maps:get(definition, Base), [S] = maps:get(steps, D),
        Base#{definition => D#{steps => [S#{input => binary:copy(<<"x">>, N)}]}}
    end, 1048576),
    [{deep, Deep}, {bytes, Bytes#{command_id => <<"byte">>}},
        {nodes, Nodes#{command_id => <<"node">>}}, {step, Step#{command_id => <<"step">>}}].

%% Find the last accepted size and prove the very next one is rejected.
maximum(Type, Build, Upper) ->
    N = largest(fun(X) -> element(1, loom_protocol:validate(Type, Build(X))) =:= ok end, 0, Upper),
    ?assertMatch({ok, _}, loom_protocol:validate(Type, Build(N))),
    ?assertMatch({error, #{reason := payload_limit_exceeded}}, loom_protocol:validate(Type, Build(N + 1))),
    Build(N).
largest(_, Low, High) when Low =:= High -> Low;
largest(F, Low, High) ->
    Mid = (Low + High + 1) div 2,
    case F(Mid) of true -> largest(F, Mid, High); false -> largest(F, Low, Mid - 1) end.
nested(N) -> lists:foldl(fun(_, V) -> #{<<"nested">> => V} end, null, lists:seq(1, N)).

activity_window() ->
    Build = fun(N) -> #{schema_version => 1, kind => event, level => info,
        text => <<"fixture">>, metadata => lists:duplicate(N, 0)} end,
    Count = largest(fun(N) -> iolist_size(json:encode(Build(N))) =< 4096 end, 0, 4096),
    Event = Build(Count),
    ?assertMatch({ok, _}, loom_protocol:validate(activity, Event)),
    ?assert(iolist_size(json:encode(Build(Count + 1))) > 4096),
    #activity{id = <<"execution-payloads">>, data = #{next_sequence => 65,
        entries => [Event#{sequence => N, at_unix_ms => 1, redaction => applied} || N <- lists:seq(64, 1, -1)]}}.

postgres_test_() -> case os:getenv("LOOM_PG_ENGINE_TEST") of
    "1" -> {timeout, 120, fun postgres/0}; _ -> [] end.
postgres() ->
    {ok, _} = application:ensure_all_started(loom_core),
    C = #{host => <<"127.0.0.1">>, port => list_to_integer(os:getenv("LOOM_PG_TEST_PORT")),
        database => <<"loom_pg3">>, username => <<"loom_runtime">>,
        password => list_to_binary(os:getenv("LOOM_PG_TEST_RUNTIME_PASSWORD")), tls => local},
    {ok, Pool} = loom_pg_pool:start(loom_pg_payload_pool, C),
    try
        rollback_oversize(Pool),
        persist_submissions(Pool),
        [complete_output(Pool, Mode) || Mode <- [deep, bytes, nodes]],
        retained_activity(Pool),
        loom_pg_collections_tests:postgres(Pool)
    after loom_pg_pool:stop(Pool) end.

rollback_oversize(Pool) ->
    {ok, Store} = loom_store_pg:open(<<"payload-rollback">>, Pool),
    try
        Before = loom_store:next_event_id(Store),
        ?assertError({postgres, invalid_store_value}, loom_store:transaction(Store, fun() ->
            _ = loom_store:next_event_id(Store),
            ok = loom_store:put(Store, capacity_controls, #capacity_control{id = <<"marker">>, data = #{}}),
            loom_store:put(Store, capacity_controls, #capacity_control{id = <<"oversize">>,
                data = binary:copy(<<"x">>, 4194304)})
        end)),
        ?assertEqual({error, not_found}, loom_store:get(Store, capacity_controls, <<"marker">>)),
        ?assertEqual({error, not_found}, loom_store:get(Store, capacity_controls, <<"oversize">>)),
        ?assertEqual(Before + 1, loom_store:next_event_id(Store))
    after loom_store_pg:close(Store) end.

persist_submissions(Pool) ->
    %% Pause local dispatch: maximum submitted input can exceed the separate
    %% derived operation-envelope budget. Persistence must still accept it.
    Options = options(<<"payload-admission">>, Pool, none),
    {ok, I} = loom_instance:start_link(Options), unlink(I),
    Saved = try
        {ok, _} = loom_control:set_capacity(I, context(), #{schema_version => 1,
            command_id => <<"pause">>, expected_revision => 0, max_workers => 0,
            reason => <<"Inspect maximum admitted payloads before dispatch">>}),
        Store = store(I),
        lists:map(fun({_Name, Command}) ->
            {ok, #{workflow_id := Id}} = loom_control:submit(I, context(), Command),
            {ok, P} = loom_store:get(Store, projects, Id),
            ?assertEqual(Command, maps:get(submission, loom_workflow:metadata(P))),
            {Id, Command}
        end, submissions())
    after stop(I) end,
    {ok, I2} = loom_instance:start_link(Options), unlink(I2),
    try
        [begin
            {ok, P} = loom_store:get(store(I2), projects, Id),
            ?assertEqual(Command, maps:get(submission, loom_workflow:metadata(P))),
            ?assertMatch({ok, #{workflow_id := Id}}, loom_control:submit(I2, context(), Command))
        end || {Id, Command} <- Saved]
    after stop(I2) end.

complete_output(Pool, Mode) ->
    Options = options(<<"payload-output-", (atom_to_binary(Mode))/binary>>, Pool, Mode),
    {ok, I} = loom_instance:start_link(Options), unlink(I),
    Saved = try
        {ok, #{workflow_id := Id}} = loom_control:submit(I, context(), submission(<<"output">>, null)),
        Expected = receive {output, Id, Result} -> Result after 10000 -> error(output_timeout) end,
        await_completed(I, Id, 1000),
        {ok, [E]} = loom_store:workflow_executions(store(I), [Id], 10),
        ?assertEqual(Expected, maps:get(operation_result, E#execution.result)),
        {ok, T} = loom_store:get(store(I), tasks, E#execution.task_id),
        ?assertEqual(maps:get(output, Expected), loom_workflow:output(T)),
        {Id, E, T}
    after stop(I) end,
    {ok, I2} = loom_instance:start_link(Options), unlink(I2),
    try
        {Workflow, Execution, Task} = Saved,
        ?assertEqual({ok, Execution}, loom_store:get(store(I2), executions, Execution#execution.id)),
        ?assertEqual({ok, Task}, loom_store:get(store(I2), tasks, Task#task.id)),
        await_completed(I2, Workflow, 1000)
    after stop(I2) end.

retained_activity(Pool) ->
    {ok, I} = loom_instance:start_link(options(<<"payload-activity">>, Pool, empty)), unlink(I),
    try
        {ok, #{workflow_id := Id}} = loom_control:submit(I, context(), submission(<<"activity">>, null)),
        receive {output, Id, _} -> ok after 10000 -> error(output_timeout) end,
        await_completed(I, Id, 1000),
        {ok, [E]} = loom_store:workflow_executions(store(I), [Id], 10),
        Window = (activity_window())#activity{id = E#execution.id},
        ok = loom_store:put(store(I), activity, Window),
        ?assertEqual({ok, Window}, loom_store:get(store(I), activity, E#execution.id))
    after stop(I) end.

execute(Envelope, #{mode := Mode, test := Test}) ->
    Base = (maps:with([schema_version, instance_id, scope, workflow_id, task_id,
        attempt_id, operation_id, generation, input_digest], Envelope))#{outcome => completed, output => null},
    Result = case Mode of
        deep -> Base#{output => nested(23)};
        bytes -> maximum(result, fun(N) -> Base#{output => binary:copy(<<"x">>, N)} end, 1048576);
        nodes -> maximum(result, fun(N) -> Base#{output => lists:duplicate(N, null)} end, 16384);
        empty -> Base
    end,
    ?assertMatch({ok, _}, loom_protocol:validate_result(Envelope, Result)),
    Test ! {output, maps:get(workflow_id, Envelope), Result}, Result.
authorize(_, _, _, _) -> allow.

options(Id, Pool, Mode) -> #{id => Id, storage => {postgres, Pool},
    authorization => #{module => ?MODULE, options => #{}},
    operations => #{{<<"fixture.payload">>, <<"1">>} => #{module => ?MODULE,
        options => #{mode => Mode, test => self()}, effect => read_only}}}.
submission(Id, Input) -> #{schema_version => 1, command_id => Id, host_run_id => <<"payload">>, input => Input,
    definition => #{schema_version => 1, name => <<"payload">>, definition_version => <<"1">>, policy_version => <<"1">>,
        limits => #{max_steps => 1, max_attempts => 1, max_duration_ms => 60000,
            max_output_bytes => 1048576, max_cost_microunits => 0},
        steps => [#{id => <<"payload">>, kind => operation, dependencies => [],
            operation => <<"fixture.payload">>, operation_version => <<"1">>, input => null}]}}.
context() -> #{schema_version => 1, scope => #{application => <<"fixture">>, tenant => <<"t">>, resource => <<"payload">>},
    actor => #{id => <<"operator">>, authority_ref => <<"host">>}}.
store(I) -> loom_services:store(loom_instance:options(I)).
stop(I) ->
    {loom_store_pg, #{owner := Owner}} = store(I),
    Ref = monitor(process, Owner), gen_server:stop(I, shutdown, 10000),
    receive {'DOWN', Ref, process, Owner, _} -> ok after 5000 -> error(owner_survived) end.
await_completed(_, _, 0) -> error(completion_timeout);
await_completed(I, Id, N) ->
    case loom_query:get(I, context(), #{schema_version => 1, workflow_id => Id}) of
        {ok, #{status := completed}} -> ok;
        {ok, #{status := failed} = S} -> error({unexpected_failure, S});
        _ -> timer:sleep(10), await_completed(I, Id, N - 1)
    end.
