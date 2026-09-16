-module(loom_ollama_tests).
-include_lib("eunit/include/eunit.hrl").
-export([request/4]).

explicit_model_required_test() ->
    erase(request),
    ?assertEqual({error, ollama_model_required}, loom_ollama:generate("Plan", "{}", #{http_client => ?MODULE})),
    ?assertEqual(undefined, erase(request)).

structured_request_test() ->
    put(response, response(<<"{\"tasks\":[]}">>)),
    {ok, <<"{\"tasks\":[]}">>, Metadata} = loom_ollama:generate("Plan", "{\"type\":\"object\"}",
        #{http_client => ?MODULE, model => "fixture-model", base_url => "http://localhost:1234/",
          timeout_ms => 1000, context_length => 4096, max_tokens => 512}),
    {post, {"http://localhost:1234/api/chat", [], "application/json", Body}, HttpOptions, _} = erase(request),
    #{<<"model">> := <<"fixture-model">>, <<"stream">> := false, <<"keep_alive">> := 0,
      <<"format">> := #{<<"type">> := <<"object">>},
      <<"options">> := #{<<"num_ctx">> := 4096, <<"num_predict">> := 512}} = json:decode(Body),
    ?assertEqual(1000, proplists:get_value(timeout, HttpOptions)),
    ?assertEqual(7, maps:get(output_tokens, Metadata)).

planner_and_review_contracts_test() ->
    Graph = <<"{\"tasks\":[{\"id\":\"a\",\"title\":\"Task\",\"description\":\"Work\",\"acceptance_criteria\":[\"Done\"],\"dependencies\":[]}]}">>,
    put(response, response(Graph)),
    {ok, Plan} = loom_planner_adapter_ollama:plan(#{objective => <<"Do work">>}, #{http_client => ?MODULE, model => "fixture-model"}),
    ?assertMatch([_], maps:get(<<"tasks">>, Plan)),
    put(response, response(<<"{\"verdict\":\"accept\",\"feedback\":\"Tests pass\",\"findings\":[]}">>)),
    {ok, Review} = loom_review_adapter_ollama:review(#{}, #{http_client => ?MODULE, model => "fixture-model"}),
    ?assertEqual(<<"accept">>, maps:get(<<"verdict">>, Review)),
    erase(request).

errors_are_not_plans_test_() ->
    [{Name, fun() ->
        put(response, Response),
        ?assertEqual(Expected, loom_planner_adapter_ollama:plan(#{}, #{http_client => ?MODULE, model => "fixture-model"})),
        erase(request)
    end} || {Name, Response, Expected} <- [
        {"connection", {error, econnrefused}, {error, {ollama_request_failed, econnrefused}}},
        {"missing model", {ok, {{"HTTP/1.1", 404, "Not Found"}, [], <<"missing model">>}},
            {error, {ollama_http_error, 404, <<"missing model">>}}},
        {"truncated generation", http(<<"{\"done\":true,\"done_reason\":\"length\"}">>),
            {error, ollama_output_truncated}},
        {"invalid envelope", http(<<"not json">>), {error, invalid_ollama_response}},
        {"invalid content", http(<<"{\"done\":true,\"message\":{\"content\":42}}">>),
            {error, invalid_ollama_response}},
        {"incomplete", http(<<"{\"done\":false,\"message\":{\"content\":\"{}\"}}">>),
            {error, invalid_ollama_response}},
        {"missing graph", response(<<"{}">>), {error, missing_structured_output}}
    ]].

response(Content) -> http(iolist_to_binary(json:encode(#{done => true,
    message => #{content => Content}, prompt_eval_count => 12, eval_count => 7}))).
http(Body) -> {ok, {{"HTTP/1.1", 200, "OK"}, [], Body}}.

request(Method, Request, Options, ResponseOptions) ->
    put(request, {Method, Request, Options, ResponseOptions}),
    erase(response).
