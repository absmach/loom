-module(loom_planner_adapter_claude_tests).

-include_lib("eunit/include/eunit.hrl").

decodes_direct_graph_test() ->
    Json = <<"{\"tasks\":[{\"id\":\"a\"}]}">>,
    {ok, Graph} = loom_planner_adapter_claude:decode_output(Json),
    ?assertMatch(#{<<"tasks">> := [_]}, Graph).

decodes_claude_structured_envelope_test() ->
    Json = <<"{\"structured_output\":{\"tasks\":[{\"id\":\"a\"}]},\"result\":\"ok\"}">>,
    {ok, Graph} = loom_planner_adapter_claude:decode_output(Json),
    ?assertMatch(#{<<"tasks">> := [_]}, Graph).

decodes_envelope_after_diagnostics_test() ->
    Output = <<"Warning: optional integration unavailable\n"
        "{\"structured_output\":{\"tasks\":[]}}\n">>,
    {ok, Graph} = loom_planner_adapter_claude:decode_output(Output),
    ?assertEqual([], maps:get(<<"tasks">>, Graph)).

returns_decode_error_test() ->
    ?assertMatch({error, {invalid_planner_output, _}}, loom_planner_adapter_claude:decode_output("not json")).

schema_is_valid_json_schema_test() ->
    Schema = json:decode(list_to_binary(loom_planner_adapter_claude:schema())),
    ?assertEqual(<<"object">>, maps:get(<<"type">>, Schema)),
    ?assertEqual([<<"tasks">>], maps:get(<<"required">>, Schema)).

build_prompt_includes_suggested_decomposition_test() ->
    Prompt = loom_planner_adapter_claude:build_prompt(#{
        objective => <<"Build planning">>,
        constraints => [<<"OTP">>],
        non_goals => [<<"UI">>],
        acceptance_criteria => [<<"DAG validates">>],
        suggested_decomposition => [<<"Parser first">>]
    }),
    ?assert(string:find(Prompt, "Build planning") =/= nomatch),
    ?assert(string:find(Prompt, "Parser first") =/= nomatch).

plan_uses_configured_runtime_command_test() ->
    Output = <<"{\"tasks\":[]}">>,
    {ok, Graph} = loom_planner_adapter_claude:plan(#{objective => <<"test">>}, #{
        command => "printf",
        args => [binary_to_list(Output)]
    }),
    ?assertEqual([], maps:get(<<"tasks">>, Graph)),
    ?assert(maps:is_key(runtime, Graph)).
