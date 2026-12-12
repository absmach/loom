%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

-module(loom_protocol_tests).
-include_lib("eunit/include/eunit.hrl").

definition() ->
    {ok, [Definition]} = file:consult(filename:join([
        filename:dirname(?FILE), "../../../test/fixtures/embedded_workflow.term"])),
    Definition.

scope() -> #{application => <<"fixture">>, tenant => <<"tenant">>, resource => <<"resource">>}.
operation() -> #{schema_version => 1, instance_id => <<"instance">>, scope => scope(),
    workflow_id => <<"workflow">>, task_id => <<"draft">>, attempt_id => <<"attempt">>,
    operation_id => <<"operation">>, operation => <<"fixture.draft">>, operation_version => <<"1">>,
    generation => 1, input_digest => binary:copy(<<"a">>, 64), deadline_unix_ms => 10000,
    input => #{}, effect => read_only, max_output_bytes => 256}.
result() -> (maps:with([schema_version, instance_id, scope, workflow_id, task_id,
    attempt_id, operation_id, generation, input_digest], operation()))#{outcome => completed, output => #{}}.

fixture_and_allowlist_test() ->
    D = definition(),
    ?assertEqual({ok, D}, loom_protocol:validate_definition(D,
        [{<<"fixture.draft">>, <<"1">>}, {<<"fixture.review">>, <<"1">>}])),
    ?assertMatch({error, #{reason := {unregistered_operations, [<<"review">>]}}},
        loom_protocol:validate_definition(D, [{<<"fixture.draft">>, <<"1">>}])),
    ?assertMatch({error, #{reason := invalid_registry}},
        loom_protocol:validate_definition(D, [{<<"fixture.draft">>, <<"1">>} | malformed])).

topology_test() ->
    D = definition(), [A, B, C] = maps:get(steps, D),
    ?assertMatch({error, _}, loom_graph:validate_dependencies([A | malformed])),
    ?assertMatch({error, _}, loom_graph:validate_dependencies([
        A#{dependencies => [<<"draft">> | malformed]}])),
    BadGraphs = [D#{steps => [A, A]},
        D#{steps => [A#{dependencies => [<<"review">>]}, B, C]},
        D#{steps => [A#{dependencies => [<<"missing">>]}, B]},
        D#{steps => [A, B#{dependencies => [<<"draft">>, <<"draft">>]}]},
        D#{limits => (maps:get(limits, D))#{max_steps => 1}}],
    lists:foreach(fun(Graph) ->
        ?assertMatch({error, _}, loom_protocol:validate(definition, Graph)),
        Submission = #{schema_version => 1, command_id => <<"start">>, host_run_id => <<"run">>,
            definition => Graph, input => #{}},
        ?assertMatch({error, _}, loom_protocol:validate(submission, Submission))
    end, BadGraphs).

admission_policy_test() ->
    D = definition(),
    ?assertMatch({ok, _}, loom_protocol:validate(definition, D)),
    [?assertMatch({ok, _}, loom_protocol:validate(definition, D#{admission_policy => Policy})) || Policy <- [fail, suspend]],
    [?assertMatch({error, _}, loom_protocol:validate(definition, D#{admission_policy => Policy})) || Policy <- [retry, true, <<"suspend">>]].

strict_context_test() ->
    Context = #{schema_version => 1, scope => scope(),
        actor => #{id => <<"actor">>, authority_ref => <<"grant">>}},
    ?assertEqual({ok, Context}, loom_protocol:validate(context, Context)),
    ?assertMatch({error, #{reason := unknown_field}},
        loom_protocol:validate(context, Context#{token => <<"secret">>})),
    ?assertMatch({error, #{reason := unsupported_version}},
        loom_protocol:validate(context, Context#{schema_version => 2})),
    ?assertMatch({error, #{path := [scope, tenant], reason := required}},
        loom_protocol:validate(context, Context#{scope => maps:remove(tenant, scope())})).

safe_payload_test() ->
    Op = operation(),
    Bad = [self(), make_ref(), fun() -> ok end, {record, secret}, [1 | improper],
        #{atom_key => 1}, <<255>>, lists:foldl(fun(_, A) -> [A] end, 0, lists:seq(1, 30)),
        binary:copy(<<"x">>, 1048577), lists:duplicate(17000, 0), #{<<"n">> => 9007199254740992}],
    lists:foreach(fun(Input) ->
        ?assertMatch({error, _}, loom_protocol:validate(operation, Op#{input => Input}))
    end, Bad),
    %% Escaping is included in the byte budget, not only the unencoded strings.
    ?assertMatch({error, #{reason := payload_limit_exceeded}},
        loom_protocol:validate(operation, Op#{input => binary:copy(<<0>>, 200000)})),
    ?assertMatch({ok, _}, loom_protocol:validate(operation,
        Op#{input => #{<<"array">> => [true, false, null, 1.25, -3, <<"text">>]}})).

canonical_digest_test() ->
    Op = operation(),
    A = Op#{input => maps:from_list([{<<"z">>, 1}, {<<"a">>, #{<<"b">> => 2}}])},
    B = Op#{input => maps:from_list([{<<"a">>, #{<<"b">> => 2}}, {<<"z">>, 1}])},
    {ok, Digest} = loom_protocol:digest(operation, A),
    ?assertEqual(64, byte_size(Digest)),
    ?assertEqual({ok, Digest}, loom_protocol:digest(operation, B)),
    ?assertNotEqual({ok, Digest}, loom_protocol:digest(operation, B#{generation => 2})),
    ?assertNotEqual(loom_protocol:digest(operation, Op#{input => 1}),
        loom_protocol:digest(operation, Op#{input => 1.0})),
    ?assertMatch({error, _}, loom_protocol:digest(unknown, Op)).

result_correlation_test() ->
    Op = operation(), R = result(),
    ?assertEqual({ok, R}, loom_protocol:validate_result(Op, R)),
    Variants = [R#{instance_id => <<"other">>}, R#{scope => (scope())#{tenant => <<"other">>}},
        R#{generation => 2}, R#{attempt_id => <<"other">>},
        R#{operation_id => <<"other">>}, R#{input_digest => binary:copy(<<"b">>, 64)}],
    lists:foreach(fun(Other) ->
        ?assertMatch({error, #{reason := stale_or_mismatched_result}},
            loom_protocol:validate_result(Op, Other))
    end, Variants),
    ?assertMatch({error, #{reason := output_limit_exceeded}},
        loom_protocol:validate_result(Op, R#{output => binary:copy(<<"x">>, 257)})),
    ?assertMatch({error, #{path := [receipt_ref], reason := required}},
        loom_protocol:validate_result(Op#{effect => idempotent_mutation}, R)),
    ?assertMatch({ok, _}, loom_protocol:validate_result(Op#{effect => idempotent_mutation},
        R#{receipt_ref => <<"committed-operation">>})).

gate_binding_schema_test() ->
    Gate = #{schema_version => 1, command_id => <<"decision">>, workflow_id => <<"workflow">>,
        expected_revision => 3, gate_id => <<"gate-occurrence">>,
        candidate_digest => binary:copy(<<"a">>, 64), evidence_digest => binary:copy(<<"b">>, 64),
        policy_version => <<"1">>, decision => approve, receipt_ref => <<"host-decision">>},
    ?assertEqual({ok, Gate}, loom_protocol:validate(gate_decision, Gate)),
    lists:foreach(fun(Key) ->
        ?assertMatch({error, #{reason := required}},
            loom_protocol:validate(gate_decision, maps:remove(Key, Gate)))
    end, [candidate_digest, evidence_digest, gate_id, policy_version, receipt_ref]),
    ?assertMatch({error, _}, loom_protocol:validate(gate_decision,
        Gate#{candidate_digest => <<"not-a-digest">>})).

query_bounds_test() ->
    Q = #{schema_version => 1, workflow_id => <<"run">>, after_sequence => 0, limit => 50},
    ?assertEqual({ok, Q}, loom_protocol:validate(query, Q)),
    ?assertEqual({ok, <<"9f0a42ee34715a8e5f6b97c7254dc98eefbbb1db67a875fe9767c15bdc4750ea">>},
        loom_protocol:digest(query, Q)),
    ?assertMatch({error, _}, loom_protocol:validate(query, Q#{limit => 501})),
    ?assertMatch({error, _}, loom_protocol:validate(query, Q#{after_sequence => -1})),
    ?assertMatch({ok, _}, loom_protocol:validate(query, Q#{types => [<<"workflow_gate_decided">>]})),
    [?assertMatch({error, _}, loom_protocol:validate(query, Q#{types => Types})) ||
        Types <- [[], [workflow_gate_decided], [<<>>], lists:duplicate(17, <<"event">>) ]].

aggregate_bounds_test() ->
    Q = #{schema_version => 1, created_from_unix_ms => 0, created_before_unix_ms => 1000},
    ?assertEqual({ok, Q}, loom_protocol:validate(workflow_aggregate, Q)),
    ?assertMatch({ok, _}, loom_protocol:validate(workflow_aggregate, Q#{include_execution => true})),
    ?assertMatch({ok, _}, loom_protocol:validate(workflow_aggregate, Q#{attempt_scan_limit => 1})),
    ?assertMatch({ok,_},loom_protocol:validate(workflow_aggregate,Q#{scan_limit=>200000,attempt_scan_limit=>200000,execution_scan_limit=>200000})),
    [?assertMatch({error,_},loom_protocol:validate(workflow_aggregate,Q#{execution_scan_limit=>Bad}))||Bad<-[0,200001,<<"1">>]],
    [?assertMatch({error, _}, loom_protocol:validate(workflow_aggregate, Q#{attempt_scan_limit => Bad})) || Bad <- [0, 200001, <<"1">>]],
    ?assertMatch({error, _}, loom_protocol:validate(workflow_aggregate, Q#{include_execution => <<"true">>})),
    L = Q#{after_id => <<>>, limit => 20},
    ?assertEqual({ok, L}, loom_protocol:validate(workflow_list, L)),
    ?assertMatch({ok, _}, loom_protocol:validate(workflow_list, L#{order => created_desc, cursor => <<>>, scan_limit => 1})),
    [?assertMatch({error, _}, loom_protocol:validate(workflow_list, Bad)) || Bad <-
        [L#{scan_limit => 0}, L#{scan_limit => 200001}, L#{order => created_desc, after_id => <<"old">>},
         L#{cursor => <<"new">>}, L#{order => created_desc, cursor => binary:copy(<<"x">>, 1025)}]],
    lists:foreach(fun(Bad) -> ?assertMatch({error, _}, loom_protocol:validate(workflow_aggregate, Bad)) end,
        [Q#{created_before_unix_ms => 0}, Q#{created_from_unix_ms => 1001},
         Q#{created_from_unix_ms => -1}, Q#{created_before_unix_ms => 9007199254740992},
         Q#{after_id => <<>>}, maps:remove(created_before_unix_ms, Q)]),
    ?assertMatch({error, #{reason := incomplete_time_range}},
        loom_protocol:validate(workflow_list, maps:remove(created_before_unix_ms, L))).

commands_and_events_test() ->
    Common = #{schema_version => 1, command_id => <<"command">>,
        workflow_id => <<"workflow">>, expected_revision => 2},
    Answer = Common#{question_id => <<"question">>, question_revision => 1,
        answer => #{<<"choice">> => <<"continue">>}},
    Cancel = Common#{reason => <<"operator request">>},
    Event = #{schema_version => 1, instance_id => <<"instance">>, scope => scope(),
        workflow_id => <<"workflow">>, sequence => 1, workflow_revision => 2,
        type => <<"workflow.started">>, at_unix_ms => 10000, data => #{}},
    Submit = #{schema_version => 1, command_id => <<"start">>, host_run_id => <<"host-run">>,
        definition => definition(), input => #{}},
    lists:foreach(fun({Type, Value}) ->
        ?assertEqual({ok, Value}, loom_protocol:validate(Type, Value)),
        ?assertMatch({error, #{reason := unsupported_version}},
            loom_protocol:validate(Type, Value#{schema_version => 0}))
    end, [{question_answer, Answer}, {cancel, Cancel}, {event, Event}, {submission, Submit}]),
    ?assertMatch({error, _}, loom_protocol:validate(event, Event#{sequence => 0})),
    ?assertMatch({error, _}, loom_protocol:validate(question_answer,
        Answer#{question_revision => -1})),
    ?assertMatch({error, _}, loom_protocol:validate(cancel,
        Cancel#{reason => binary:copy(<<"x">>, 4097)})).


bulk_bounds_test() ->
    T = #{workflow_id => <<"run">>, expected_revision => 1},
    C = #{schema_version => 1, command_id => <<"bulk">>, reason => <<"stop">>, targets => [T]},
    ?assertEqual({ok, C}, loom_protocol:validate(bulk_cancel, C)),
    Bad = [C#{targets => []}, C#{targets => [T, T]}, C#{targets => lists:duplicate(21, T)},
        C#{targets => [T#{expected_revision => -1}]}, C#{targets => [T#{scope => #{}}]},
        C#{reason => <<" ">>}, C#{reason => binary:copy(<<"x">>, 4097)},
        C#{filters => #{status => active}}],
    [?assertMatch({error, #{code := invalid_input}}, loom_protocol:validate(bulk_cancel, V)) || V <- Bad],
    ?assertMatch({ok, _}, loom_protocol:validate(bulk_result, #{schema_version => 1, command_id => <<"bulk">>})).


bulk_select_bounds_test() ->
    C = #{schema_version => 1, command_id => <<"b">>, reason => <<"stop">>, operation => cancel,
        selection => #{name => <<"agent">>, where => [#{path => [<<"input">>, <<"k">>], equals => 1}]}},
    ?assertEqual({ok, C}, loom_protocol:validate(bulk_select, C)),
    ?assertMatch({ok, _}, loom_protocol:validate(bulk_select, C#{operation => rewind, step_id => <<"s">>,
        journal => fresh, limit => 1000})),
    Bad = [C#{operation => delete}, C#{limit => 0}, C#{limit => 1001}, C#{reason => <<" ">>},
        C#{selection => #{colour => red}}, C#{selection => #{status => gone}},
        C#{selection => #{created_from_unix_ms => 0}},
        C#{selection => #{created_from_unix_ms => 5, created_before_unix_ms => 5}},
        C#{selection => #{where => [#{path => [<<"other">>, <<"k">>], equals => 1}]}},
        maps:remove(selection, C), C#{targets => []}],
    [?assertMatch({error, #{code := invalid_input}}, loom_protocol:validate(bulk_select, V)) || V <- Bad],
    P = #{schema_version => 1, operation => pause, selection => #{tag => <<"t">>}},
    ?assertEqual({ok, P}, loom_protocol:validate(bulk_preview, P)),
    ?assertMatch({error, _}, loom_protocol:validate(bulk_preview, P#{command_id => <<"b">>})).


rewind_step_inputs_bounds_test() ->
    I = #{step_id => <<"b">>, input => #{<<"q">> => 1}},
    C = #{schema_version => 1, command_id => <<"r">>, workflow_id => <<"w">>, step_id => <<"b">>,
        step_inputs => [I]},
    ?assertEqual({ok, C}, loom_protocol:validate(rewind, C)),
    Bad = [C#{step_inputs => []}, C#{step_inputs => [I, I]}, C#{step_inputs => [maps:remove(input, I)]},
        C#{step_inputs => [I#{kind => operation}]},
        C#{step_inputs => [I#{step_id => <<"s", (integer_to_binary(N))/binary>>} || N <- lists:seq(1, 33)]}],
    [?assertMatch({error, #{code := invalid_input}}, loom_protocol:validate(rewind, V)) || V <- Bad].


bulk_retry_bounds_test() ->
    T = #{workflow_id => <<"run">>, expected_revision => 1, step_id => <<"draft">>, attempt_id => <<"original">>},
    C = #{schema_version => 1, command_id => <<"bulk-retry">>, reason => <<"verified retry">>, targets => [T]},
    ?assertEqual({ok, C}, loom_protocol:validate(bulk_retry, C)),
    Bad = [C#{targets => []}, C#{targets => [T, T#{attempt_id => <<"second">>}]},
        C#{targets => lists:duplicate(21, T)}, C#{targets => [maps:remove(attempt_id, T)]},
        C#{targets => [T#{step_id => <<>>}]}, C#{targets => [T#{expected_revision => -1}]},
        C#{targets => [T#{input => #{}}]}, C#{targets => [T#{receipt_ref => <<"forged">>}]},
        C#{reason => <<" ">>}, C#{reason => binary:copy(<<"x">>, 4097)}, C#{filters => #{}}],
    [?assertMatch({error, #{code := invalid_input}}, loom_protocol:validate(bulk_retry, V)) || V <- Bad].

automatic_retry_policy_test() ->
    D = definition(), [A | Rest] = maps:get(steps, D),
    Limits = maps:get(limits, D),
    WithRetry = fun(R) -> D#{steps => [A#{retry => R} | Rest]} end,
    Policy = #{max_attempts => 2, initial_delay_ms => 10, backoff_factor => 2, max_delay_ms => 100},
    ?assertMatch({ok, _}, loom_protocol:validate(definition,
        (WithRetry(Policy))#{limits => Limits#{max_attempts => 2}})),
    ?assertMatch({ok, _}, loom_protocol:validate(definition,
        (WithRetry(#{max_attempts => 2}))#{limits => Limits#{max_attempts => 2}})),
    ?assertMatch({error, #{reason := retry_exceeds_max_attempts}}, loom_protocol:validate(definition,
        (WithRetry(Policy#{max_attempts => 3}))#{limits => Limits#{max_attempts => 2}})),
    ?assertMatch({error, #{reason := invalid_retry_delay}}, loom_protocol:validate(definition,
        (WithRetry(Policy#{max_delay_ms => 5}))#{limits => Limits#{max_attempts => 2}})),
    [?assertMatch({error, _}, loom_protocol:validate(definition, (WithRetry(Bad))#{limits => Limits#{max_attempts => 5}}))
        || Bad <- [#{max_attempts => 1}, #{}, Policy#{jitter => true}, Policy#{backoff_factor => 0}]],
    Repair = A#{retry => #{max_attempts => 2}, repair => #{group_id => <<"g">>,
        evidence_step => <<"missing">>, max_repairs => 1, max_no_progress => 1}},
    ?assertMatch({error, _}, loom_protocol:validate(definition,
        D#{steps => [Repair | Rest], limits => Limits#{max_attempts => 2}})).

automatic_retry_effect_test() ->
    D = definition(), [A | Rest] = maps:get(steps, D),
    Limits = maps:get(limits, D),
    Retrying = D#{steps => [A#{retry => #{max_attempts => 2}} | Rest], limits => Limits#{max_attempts => 2}},
    Registry = fun(Entry) -> #{{<<"fixture.draft">>, <<"1">>} => Entry#{module => none},
        {<<"fixture.review">>, <<"1">>} => #{module => none, effect => read_only}} end,
    [?assertMatch({ok, _}, loom_protocol:validate_definition(Retrying, Registry(E)))
        || E <- [#{effect => read_only}, #{effect => idempotent_mutation},
                 #{effect => billable, automatic_retry => true}]],
    [?assertMatch({error, #{reason := retry_effect_not_permitted, path := [steps, <<"draft">>, retry]}},
        loom_protocol:validate_definition(Retrying, Registry(E)))
        || E <- [#{effect => billable}, #{effect => billable, automatic_retry => false},
                 #{effect => uncertain_mutation}, #{effect => uncertain_mutation, automatic_retry => true}]],
    ?assertMatch({ok, _}, loom_protocol:validate_definition(D, Registry(#{effect => uncertain_mutation}))).

automatic_retry_delay_test() ->
    P = #{max_attempts => 10, initial_delay_ms => 100, backoff_factor => 3, max_delay_ms => 1000},
    ?assertEqual([100, 300, 900, 1000, 1000], [loom_retry:delay(P, N) || N <- lists:seq(1, 5)]),
    ?assertEqual(1000, loom_retry:delay(#{max_attempts => 2}, 1)),
    ?assertEqual(60000, loom_retry:delay(#{max_attempts => 100}, 99)),
    ?assertEqual(0, loom_retry:delay(#{max_attempts => 3, initial_delay_ms => 0}, 3)),
    %% A provider hint lengthens the delay past the exponential cap, never shortens it.
    ?assertEqual(5000, loom_retry:delay(P, 1, 5000)),
    ?assertEqual(900, loom_retry:delay(P, 3, 10)),
    ?assertEqual(86400000, loom_retry:delay(P, 1, 86400000)).

retryable_result_test() ->
    [?assertMatch({ok, _}, loom_protocol:validate_result(operation(), (result())#{outcome => failed, retryable => V}))
        || V <- [true, false]],
    ?assertMatch({error, _}, loom_protocol:validate_result(operation(), (result())#{retryable => <<"no">>})),
    [?assertMatch({ok, _}, loom_protocol:validate_result(operation(), (result())#{outcome => failed, retry_after_ms => V}))
        || V <- [0, 86400000]],
    [?assertMatch({error, _}, loom_protocol:validate_result(operation(), (result())#{retry_after_ms => V}))
        || V <- [-1, 86400001, <<"5">>]].

sleep_wait_and_condition_schema_test() ->
    D = definition(), [A, B | _] = maps:get(steps, D),
    Sleep = #{id => <<"pause">>, kind => sleep, dependencies => [<<"draft">>], duration_ms => 1000},
    ?assertMatch({ok, _}, loom_protocol:validate(definition, D#{steps => [A, Sleep]})),
    [?assertMatch({error, _}, loom_protocol:validate(definition, D#{steps => [A, Sleep#{duration_ms => V}]}))
        || V <- [0, 31536000001, <<"1">>]],
    %% A year is the longest.
    ?assertMatch({ok, _}, loom_protocol:validate(definition, D#{steps => [A, Sleep#{duration_ms => 31536000000}]})),
    Wait = #{id => <<"review">>, kind => wait, dependencies => [], signal_name => <<"reviewed">>, timeout_ms => 10},
    [?assertMatch({ok, _}, loom_protocol:validate(definition, D#{steps => [Wait#{on_timeout => V}]})) || V <- [fail, continue]],
    ?assertMatch({error, _}, loom_protocol:validate(definition, D#{steps => [Wait#{on_timeout => retry}]})),
    Cond = #{step => <<"draft">>, path => [<<"ok">>], equals => true},
    ?assertMatch({ok, _}, loom_protocol:validate(definition, D#{steps => [A, B#{run_if => Cond}]})),
    ?assertMatch({ok, _}, loom_protocol:validate(definition, D#{steps => [A, Sleep#{run_if => maps:remove(equals, Cond#{not_equals => null})}]})),
    ?assertMatch({error, #{reason := condition_dependency_required}},
        loom_protocol:validate(definition, D#{steps => [A, B#{run_if => Cond#{step => <<"other">>}}]})),
    ?assertMatch({error, #{reason := choose_one_comparison}},
        loom_protocol:validate(definition, D#{steps => [A, B#{run_if => Cond#{not_equals => 1}}]})),
    ?assertMatch({error, #{reason := choose_one_comparison}},
        loom_protocol:validate(definition, D#{steps => [A, B#{run_if => maps:remove(equals, Cond)}]})).

condition_matching_test() ->
    Output = #{<<"review">> => #{<<"approved">> => true, <<"score">> => 3}, <<"note">> => null},
    Eq = fun(Path, V) -> loom_condition:matches(#{path => Path, equals => V}, Output) end,
    Ne = fun(Path, V) -> loom_condition:matches(#{path => Path, not_equals => V}, Output) end,
    ?assert(Eq([<<"review">>, <<"approved">>], true)),
    ?assertNot(Eq([<<"review">>, <<"score">>], 3.0)),
    ?assert(Eq([<<"note">>], null)),
    ?assert(Eq([], Output)),
    ?assertNot(Eq([<<"missing">>], null)),
    ?assert(Ne([<<"missing">>], null)),
    ?assertNot(Ne([<<"review">>, <<"approved">>], true)),
    ?assertNot(loom_condition:matches(#{path => [], equals => null}, missing)),
    ?assert(loom_condition:matches(#{path => [<<"x">>], not_equals => 1}, missing)),
    ?assertEqual(missing, loom_condition:lookup([<<"review">>, <<"approved">>, <<"deeper">>], Output)).

condition_operators_test() ->
    P = #{<<"amount">> => 250, <<"status">> => <<"paid">>, <<"at">> => <<"2026-11-25T10:00:00Z">>,
          <<"tags">> => [<<"vip">>, <<"eu">>], <<"note">> => null, <<"email">> => <<"ops@example.com">>},
    M = fun(Path, Op, V) -> loom_condition:matches(#{path => [Path], Op => V}, P) end,
    ?assert(M(<<"status">>, in, [<<"paid">>, <<"settled">>])),
    ?assertNot(M(<<"status">>, not_in, [<<"paid">>])),
    ?assert(M(<<"missing">>, not_in, [1])),
    ?assertNot(M(<<"missing">>, in, [null])),
    ?assert(M(<<"amount">>, gte, 250) andalso M(<<"amount">>, gt, 99.5) andalso M(<<"amount">>, lt, 1000)),
    ?assertNot(M(<<"amount">>, gt, 250) orelse M(<<"amount">>, lte, 249)),
    %% Strings compare in byte order (ISO times sort); mixed types never match.
    ?assert(M(<<"at">>, gte, <<"2026-11-01">>) andalso M(<<"at">>, lt, <<"2026-12-01">>)),
    ?assertNot(M(<<"amount">>, gt, <<"1">>) orelse M(<<"status">>, lt, 5) orelse M(<<"missing">>, lt, 5)),
    ?assert(M(<<"note">>, exists, true) andalso M(<<"missing">>, exists, false)),
    ?assertNot(M(<<"missing">>, exists, true)),
    ?assert(M(<<"tags">>, contains, <<"vip">>) andalso M(<<"email">>, contains, <<"@example">>)),
    ?assertNot(M(<<"tags">>, contains, <<"us">>) orelse M(<<"amount">>, contains, 2)),
    ?assert(M(<<"email">>, starts_with, <<"ops@">>)),
    ?assertNot(M(<<"email">>, starts_with, <<"ops@example.com.">>) orelse M(<<"amount">>, starts_with, <<"2">>)),
    [?assertEqual(ok, loom_condition:valid(C)) || C <- [#{path => [], in => [1]}, #{path => [], gt => <<"a">>},
        #{path => [], exists => false}, #{path => [], contains => #{}}, #{path => [], starts_with => <<>>}]],
    [?assertEqual({error, invalid_comparison}, loom_condition:valid(C)) || C <- [#{path => [], in => []},
        #{path => [], in => lists:seq(1, 33)}, #{path => [], gt => true}, #{path => [], exists => 1},
        #{path => [], starts_with => 7}]],
    ?assertEqual({error, choose_one_comparison}, loom_condition:valid(#{path => [], gt => 1, lt => 2})),
    ?assertEqual({error, choose_one_comparison}, loom_condition:valid(#{path => []})).
