-module(loom_review_adapter_claude_tests).

-include_lib("eunit/include/eunit.hrl").

decodes_direct_review_test() ->
    Json = <<"{\"verdict\":\"accept\",\"feedback\":\"Good\",\"findings\":[]}">>,
    {ok, Review} = loom_review_adapter_claude:decode_output(Json),
    ?assertEqual(<<"accept">>, maps:get(<<"verdict">>, Review)).

decodes_structured_envelope_test() ->
    Json = <<"{\"structured_output\":{\"verdict\":\"revision_required\",\"feedback\":\"Fix it\",\"findings\":[\"bug\"]}}">>,
    {ok, Review} = loom_review_adapter_claude:decode_output(Json),
    ?assertEqual(<<"revision_required">>, maps:get(<<"verdict">>, Review)).

decodes_envelope_after_diagnostics_test() ->
    Output = <<"Warning: optional integration unavailable\n"
        "{\"structured_output\":{\"verdict\":\"accept\",\"feedback\":\"ok\",\"findings\":[]}}\n">>,
    {ok, Review} = loom_review_adapter_claude:decode_output(Output),
    ?assertEqual(<<"accept">>, maps:get(<<"verdict">>, Review)).

rejects_invalid_json_test() ->
    ?assertMatch({error, {invalid_review_output, _}}, loom_review_adapter_claude:decode_output("not-json")).

schema_is_valid_test() ->
    Schema = json:decode(list_to_binary(loom_review_adapter_claude:schema())),
    ?assertEqual([<<"verdict">>, <<"feedback">>, <<"findings">>], maps:get(<<"required">>, Schema)).

prompt_contains_diff_and_validation_test() ->
    Prompt = loom_review_adapter_claude:build_prompt(#{
        title => <<"Review me">>,
        validation => #{status => succeeded},
        diff => <<"+new line">>,
        commits => [<<"abc123">>]
    }),
    ?assert(string:find(Prompt, "+new line") =/= nomatch),
    ?assert(string:find(Prompt, "succeeded") =/= nomatch),
    ?assert(string:find(Prompt, "abc123") =/= nomatch).

review_uses_configured_command_test() ->
    Output = <<"{\"verdict\":\"accept\",\"feedback\":\"ok\",\"findings\":[]}">>,
    {ok, Review} = loom_review_adapter_claude:review(#{}, #{
        command => "printf",
        args => [binary_to_list(Output)]
    }),
    ?assertEqual(<<"accept">>, maps:get(<<"verdict">>, Review)),
    ?assert(maps:is_key(runtime, Review)).
