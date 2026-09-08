-module(loom_contract_tests).
-include_lib("eunit/include/eunit.hrl").

fixture_semantics_test_() ->
    [ {binary_to_list(maps:get(<<"file">>, Case)), fun() ->
        Value = read(maps:get(<<"file">>, Case)),
        Result = semantic(maps:get(<<"contract">>, Case), Value),
        case maps:get(<<"semantic_valid">>, Case) of
            true -> ?assertEqual(ok, Result);
            false -> ?assertMatch({error, _}, Result)
        end
      end} || Case <- read(<<"manifest.json">>), maps:get(<<"schema_valid">>, Case)].

semantic(<<"plan">>, V) -> loom_contract:check_plan(V);
semantic(<<"plan-delta">>, V) -> loom_contract:check_delta(V);
semantic(<<"execution-result">>, V) -> loom_contract:check_result(V);
semantic(_, _) -> ok. % Structural-only fixtures are checked by check_contracts.py.

revision_preview_test() ->
    Plan = read(<<"plan-valid.json">>),
    Delta = read(<<"delta-valid.json">>),
    Context = context(),
    {ok, Preview} = loom_contract:preview_delta(Plan, Delta, Context),
    ?assertEqual(2, maps:get(revision, Preview)),
    ?assertEqual(5, length(maps:get(<<"tasks">>, maps:get(plan, Preview)))),
    ?assertEqual(4, length(maps:get(<<"tasks">>, Plan))),
    ?assertEqual({error, {revision_conflict, 2}}, loom_contract:preview_delta(Plan, Delta, Context#{<<"revision">> => 2})),
    ?assertEqual({error, tenant_mismatch}, loom_contract:preview_delta(Plan, Delta, Context#{<<"tenant_id">> => <<"other">>})),
    ?assertEqual({error, job_mismatch}, loom_contract:preview_delta(Plan, Delta, Context#{<<"job_id">> => <<"other">>})),
    lists:foreach(fun(Status) ->
        ?assertEqual({error, terminal_job}, loom_contract:preview_delta(Plan, Delta, Context#{<<"status">> => Status}))
    end, [<<"completed">>, <<"failed">>, <<"cancelled">>]).

revision_preserves_started_and_historical_specs_test() ->
    Plan = read(<<"plan-valid.json">>),
    [Coder | _] = maps:get(<<"tasks">>, Plan),
    Delta = (read(<<"delta-valid.json">>))#{<<"operations">> => [#{<<"op">> => <<"replace">>,
        <<"task">> => Coder#{<<"description">> => <<"Changed">>}}],
        <<"completion">> => maps:get(<<"completion">>, Plan)},
    Context = context(),
    States = maps:get(<<"task_states">>, Context),
    lists:foreach(fun(Status) ->
        C = Context#{<<"task_states">> => States#{<<"code">> => Status}},
        ?assertEqual({error, {immutable_task, <<"code">>}}, loom_contract:preview_delta(Plan, Delta, C))
    end, [<<"starting">>, <<"running">>, <<"waiting_approval">>, <<"completed">>, <<"failed">>, <<"cancelled">>]),
    ?assertMatch({ok, _}, loom_contract:preview_delta(Plan, Delta, Context)).

revision_validates_entire_batch_test() ->
    Plan = read(<<"plan-valid.json">>),
    Delta = read(<<"delta-valid.json">>),
    Remove = #{<<"op">> => <<"remove">>, <<"task_id">> => <<"code">>},
    Broken = Delta#{<<"operations">> => maps:get(<<"operations">>, Delta) ++ [Remove]},
    ?assertMatch({error, _}, loom_contract:preview_delta(Plan, Broken, context())),
    ?assertEqual(4, length(maps:get(<<"tasks">>, Plan))),
    [Coder | _] = maps:get(<<"tasks">>, Plan),
    Cycle = Coder#{<<"dependencies">> => [#{<<"task_id">> => <<"publish">>}]},
    D = Delta#{<<"operations">> => [#{<<"op">> => <<"replace">>, <<"task">> => Cycle}],
        <<"completion">> => maps:get(<<"completion">>, Plan)},
    ?assertEqual({error, {invalid_graph, [cyclic_dependencies]}}, loom_contract:preview_delta(Plan, D, context())).

result_fencing_and_outputs_test() ->
    Result = read(<<"result-review-revision.json">>),
    Review = find_task(<<"review">>, read(<<"plan-valid.json">>)),
    ?assertEqual(ok, loom_contract:check_result(Result, Result, Review)),
    lists:foreach(fun(Key) ->
        Old = maps:get(Key, Result),
        Changed = case is_integer(Old) of true -> Old + 1; false -> <<"different">> end,
        ?assertEqual({error, {correlation_mismatch, Key}},
            loom_contract:check_result(Result, Result#{Key => Changed}, Review))
    end, [<<"tenant_id">>, <<"job_id">>, <<"task_id">>, <<"execution_id">>, <<"task_revision">>, <<"attempt">>, <<"fence_token">>]),
    ?assertEqual({error, output_contract_mismatch}, loom_contract:check_result(Result#{<<"artifacts">> => []}, Result, Review)).

dependency_outcomes_test() ->
    Review = read(<<"result-review-revision.json">>),
    ?assertEqual(unsatisfied, loom_contract:dependency_state(#{}, Review)),
    ?assertEqual(eligible, loom_contract:dependency_state(#{<<"when">> => <<"completed">>}, Review)),
    ?assertEqual(unsatisfied, loom_contract:dependency_state(#{<<"when">> => <<"review_accepted">>}, Review)),
    Accepted = Review#{<<"result">> => #{<<"verdict">> => <<"accept">>}},
    ?assertEqual(eligible, loom_contract:dependency_state(#{}, Accepted)),
    ?assertEqual(unsatisfied, loom_contract:dependency_state(#{<<"when">> => <<"tests_passed">>}, Accepted)),
    Tests = Review#{<<"result_schema">> => <<"test-result.v1">>, <<"result">> => #{<<"verdict">> => <<"failed">>}},
    ?assertEqual(unsatisfied, loom_contract:dependency_state(#{}, Tests)),
    ?assertEqual(eligible, loom_contract:dependency_state(#{<<"when">> => <<"completed">>}, Tests)),
    Failed = read(<<"result-failed.json">>),
    ?assertEqual(eligible, loom_contract:dependency_state(#{<<"when">> => <<"failed">>}, Failed)),
    ?assertEqual(unsatisfied, loom_contract:dependency_state(#{<<"when">> => <<"completed">>}, Failed)),
    ?assertEqual(waiting, loom_contract:dependency_state(#{}, #{<<"status">> => <<"running">>})),
    ?assertEqual(waiting, loom_contract:dependency_state(#{}, #{})).

full_contract_is_not_silently_executed_test() ->
    {ok, Json} = file:read_file(fixture_path(<<"plan-valid.json">>)),
    ?assertMatch({error, {unsupported_plan_fields, _}}, loom_plan:build(Json, #{})).

context() -> #{<<"tenant_id">> => <<"demo">>, <<"job_id">> => <<"job-1">>,
    <<"revision">> => 1, <<"status">> => <<"running">>,
    <<"task_states">> => #{<<"code">> => <<"ready">>, <<"test">> => <<"blocked">>,
        <<"review">> => <<"blocked">>, <<"publish">> => <<"blocked">>}}.
find_task(Id, Plan) -> hd([T || T <- maps:get(<<"tasks">>, Plan), maps:get(<<"id">>, T) =:= Id]).
read(Name) ->
    {ok, Json} = file:read_file(fixture_path(Name)),
    json:decode(Json).
fixture_path(Name) -> filename:join(["test", "fixtures", "contracts", binary_to_list(Name)]).

revision_cannot_rewrite_started_descendant_inputs_test() ->
    Plan = read(<<"plan-valid.json">>),
    Coder = find_task(<<"code">>, Plan),
    Delta = (read(<<"delta-valid.json">>))#{<<"operations">> => [#{<<"op">> => <<"replace">>, <<"task">> => Coder}]},
    Context = context(),
    States = maps:get(<<"task_states">>, Context),
    ?assertEqual({error, {immutable_descendant, <<"review">>}},
        loom_contract:preview_delta(Plan, Delta, Context#{<<"task_states">> => States#{<<"review">> => <<"completed">>}})).

supersession_requires_explicit_downstream_changes_test() ->
    Plan = read(<<"plan-valid.json">>),
    Delta = read(<<"delta-valid.json">>),
    [Op] = maps:get(<<"operations">>, Delta),
    Repair = (maps:get(<<"task">>, Op))#{<<"supersedes">> => [<<"code">>]},
    Revised = Delta#{<<"operations">> => [Op#{<<"task">> => Repair}]},
    ?assertEqual({error, {supersedes_requires_terminal_task, <<"code">>}},
        loom_contract:preview_delta(Plan, Revised, context())),
    Context = context(),
    States = maps:get(<<"task_states">>, Context),
    ?assertEqual({error, {dependency_on_superseded_task, <<"code">>}},
        loom_contract:preview_delta(Plan, Revised, Context#{<<"task_states">> => States#{<<"code">> => <<"failed">>}})).

repair_delta_preserves_history_test() ->
    Plan = read(<<"plan-valid.json">>),
    Delta = read(<<"delta-repair-valid.json">>),
    Context = context(),
    States = maps:get(<<"task_states">>, Context),
    C = Context#{<<"status">> => <<"waiting_attention">>,
        <<"task_states">> => States#{<<"code">> => <<"completed">>, <<"test">> => <<"completed">>}},
    {ok, #{plan := Candidate, revision := 2}} = loom_contract:preview_delta(Plan, Delta, C),
    ?assertEqual(find_task(<<"test">>, Plan), find_task(<<"test">>, Candidate)),
    ?assertEqual(find_task(<<"code">>, Plan), find_task(<<"code">>, Candidate)),
    ?assertEqual(6, length(maps:get(<<"tasks">>, Candidate))),
    ?assertEqual([<<"test">>], maps:get(<<"supersedes">>, find_task(<<"retest">>, Candidate))),
    ?assertNot(lists:member(<<"test">>, maps:get(<<"required_tasks">>, maps:get(<<"completion">>, Candidate)))),
    ?assertEqual(Plan, read(<<"plan-valid.json">>)).

delta_cannot_recycle_removed_task_id_test() ->
    Context = context(),
    States = maps:get(<<"task_states">>, Context),
    ?assertEqual({error, {task_already_exists, <<"repair">>}},
        loom_contract:preview_delta(read(<<"plan-valid.json">>), read(<<"delta-valid.json">>),
            Context#{<<"task_states">> => States#{<<"repair">> => <<"removed">>}})).
