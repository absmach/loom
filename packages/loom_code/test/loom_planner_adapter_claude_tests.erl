-module(loom_planner_adapter_claude_tests).

-include_lib("eunit/include/eunit.hrl").
-export([run/3]).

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

rejects_error_envelope_with_partial_graph_test() ->
    ?assertEqual({error, planner_agent_reported_error}, loom_planner_adapter_claude:decode_output(
        <<"{\"is_error\":true,\"structured_output\":{\"tasks\":[]}}">>)).

schema_is_valid_json_schema_test() ->
    Schema = json:decode(list_to_binary(loom_planner_adapter_claude:schema())),
    ?assertEqual(<<"object">>, maps:get(<<"type">>, Schema)),
    ?assertEqual([<<"tasks">>], maps:get(<<"required">>, Schema)),
    ?assert(maps:is_key(<<"clarification">>, maps:get(<<"properties">>, Schema))).

intake_output_and_operator_answers_test() ->
    {ok, Graph} = loom_planner_adapter_claude:decode_output(
        <<"{\"tasks\":[],\"clarification\":{\"question\":\"Which policy?\",\"reason\":\"Policy is missing\"}}">>),
    ?assertMatch({ok, #{question := <<"Which policy?">>}}, loom_intake:question(Graph)),
    Prompt = loom_planner_adapter_claude:build_prompt(#{objective => <<"Implement">>,
        clarifications => [#{round => 1, answer => <<"Keep compatibility">>, answered_by => <<"alice">>}]}),
    ?assertNotEqual(nomatch, string:find(Prompt, "Keep compatibility")),
    ?assertNotEqual(nomatch, string:find(Prompt, "omit clarification")).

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

scoped_planning_tools_test() ->
    loom_repository_context_tests:with_repo(fun(Repo) ->
        {ok, Service} = loom_context:start_link(),
        try
            {ok, Snapshot} = loom_repository_context:open(#{repo_path => Repo}),
            Objective = #{objective => <<"Inspect the existing contract">>, repository_context => loom_repository_context:overview(Snapshot)},
            Options = #{runtime => ?MODULE, repository_snapshot => Snapshot,
                        mcp => #{command => "/bin/true", max_calls => 4},
                        runtime_options => #{env => #{"KEEP" => "value"}, timeout_ms => 10000}},
            {ok, #{planning_context := Evidence}} = loom_planner_adapter_claude:plan(Objective, Options),
            ?assertEqual(1, maps:get(calls, Evidence)),
            Token = erase(planning_token),
            ?assertEqual({error, unauthorized}, loom_context:call(Token, <<"tools/list">>, #{})),
            ?assertEqual({error, invalid_planning_mcp_configuration}, loom_planner_adapter_claude:plan(Objective, Options#{args => ["override"]})),
            ?assertEqual({error, planning_repository_required}, loom_planner_adapter_claude:plan(Objective, maps:remove(repository_snapshot, Options))),
            put(planning_runtime_failure, true),
            ?assertEqual({error, planning_mcp_session_failed}, loom_planner_adapter_claude:plan(Objective, Options)),
            FailedToken = erase(planning_token),
            ?assertEqual({error, unauthorized}, loom_context:call(FailedToken, <<"tools/list">>, #{})),
            ?assertEqual({error, unsupported_planning_mcp_configuration}, loom_planner_adapter_ollama:plan(Objective, Options))
        after erase(planning_runtime_failure), gen_server:stop(Service) end
    end).

clarification_disables_native_and_ambient_tools_test() ->
    Package = #{question => <<"Which interface is already specified?">>},
    {ok, Result} = loom_planner_adapter_claude:clarify(Package,
        #{runtime => ?MODULE, runtime_options => #{clarification_fixture => true}}),
    ?assertMatch({answer, _}, loom_clarification:normalize({ok, Result})),
    ?assertEqual({error, invalid_clarification_configuration},
        loom_planner_adapter_claude:clarify(Package, #{args => ["override"]})).

repair_protocol_and_tool_boundary_test() ->
    Package = #{task => #{title => <<"Repair">>}},
    {ok, Result} = loom_planner_adapter_claude:replan(Package,
        #{runtime => ?MODULE, runtime_options => #{repair_fixture => true}}),
    ?assertMatch({repair, _}, loom_repair:normalize({ok, Result})),
    ?assertEqual({error, invalid_repair_configuration},
        loom_planner_adapter_claude:replan(Package, #{extra_args => ["override"]})),
    Schema = json:decode(list_to_binary(loom_repair:schema())),
    ?assertEqual(false, maps:get(<<"additionalProperties">>, Schema)),
    ?assertEqual(10, maps:get(<<"maxItems">>, maps:get(<<"tasks">>, maps:get(<<"properties">>, Schema)))),
    ?assertEqual({error, unsupported_planning_mcp_configuration},
        loom_planner_adapter_ollama:replan(Package, #{mcp => #{command => "/bin/true"}})).

run(_Command, Args, #{repair_fixture := true}) ->
    ?assert(lists:member("--strict-mcp-config", Args)),
    ["--mcp-config", "{\"mcpServers\":{}}"|_] = lists:dropwhile(fun(A) -> A =/= "--mcp-config" end, Args),
    ["--tools", ""|_] = lists:dropwhile(fun(A) -> A =/= "--tools" end, Args),
    ?assertNotEqual(nomatch, string:find(lists:last(Args), "Never waive acceptance criteria")),
    {ok, #{output => <<"{\"decision\":\"repair\",\"instructions\":\"Fix parser\",\"reason\":\"Failure\",\"tasks\":[]}">>}};
run(_Command, Args, #{clarification_fixture := true}) ->
    ?assert(lists:member("--strict-mcp-config", Args)),
    ["--mcp-config", "{\"mcpServers\":{}}"|_] = lists:dropwhile(fun(A) -> A =/= "--mcp-config" end, Args),
    ["--tools", ""|_] = lists:dropwhile(fun(A) -> A =/= "--tools" end, Args),
    ?assertNotEqual(nomatch, string:find(lists:last(Args), "Never grant permissions")),
    {ok, #{output => <<"{\"decision\":\"answer\",\"answer\":\"Use the specified interface\",\"reason\":\"\"}">>}};
run(_Command, Args, #{env := Env, timeout_ms := 10000}) ->
    ?assert(lists:member("--strict-mcp-config", Args)),
    ?assert(lists:member("mcp__loom__loom_read_file", Args)),
    ?assertNot(lists:member("mcp__loom__loom_publish_finding", Args)),
    ["--tools", ""|_] = lists:dropwhile(fun(A) -> A =/= "--tools" end, Args),
    ?assertNotEqual(nomatch, string:find(lists:last(Args), "baseline a.* contract")),
    ?assertEqual("value", maps:get("KEEP", Env)),
    Token = unicode:characters_to_binary(maps:get("LOOM_MCP_TOKEN", Env)),
    put(planning_token, Token),
    case erase(planning_runtime_failure) of true -> error(simulated_runtime_failure); _ -> ok end,
    {ok, _} = loom_context:call(Token, <<"loom_read_file">>, #{<<"path">> => <<"README.md">>}),
    {ok, #{exit_status => 0, output => <<"{\"tasks\":[]}">>}}.
