-module(loom_worker_mcp_tests).
-include_lib("eunit/include/eunit.hrl").
-include("loom_code_store.hrl").
-export([run/3]).

connection_injection_and_cleanup_test() ->
    application:set_env(loom_code_store, backend, loom_code_store_ets),
    ok = loom_code_store:init(),
    P = #project{id = <<"mcp-options">>}, T = #task{id = <<"mcp-options-task">>, project_id = P#project.id, status = running},
    E = #execution{id = <<"mcp-options-exec">>, project_id = P#project.id, task_id = T#task.id},
    loom_code_store:put(projects, P), loom_code_store:put(tasks, T), loom_code_store:put(executions, E),
    {ok, Service} = loom_context:start_link(),
    try
        Config = <<"{\"model\":\"preserved\",\"mcp\":{\"other\":{\"type\":\"local\",\"command\":[\"example\"]}}}">>,
        Options = #{runtime => ?MODULE, execution_id => E#execution.id, mcp => #{command => "/bin/true"},
            runtime_options => #{env => #{"OPENCODE_CONFIG_CONTENT" => Config, "KEEP" => "value", "ERL_FLAGS" => "+S 1:1"}}},
        {ok, _} = loom_adapter_opencode:run(#{task_id => T#task.id}, Options),
        {Args, Env, Token} = erase(captured),
        ?assertEqual("value", maps:get("KEEP", Env)),
        ?assertEqual("+S 1:1", maps:get("ERL_FLAGS", Env)),
        Content = json:decode(unicode:characters_to_binary(maps:get("OPENCODE_CONFIG_CONTENT", Env))),
        ?assertEqual(<<"preserved">>, maps:get(<<"model">>, Content)),
        #{<<"other">> := _, <<"loom">> := #{<<"command">> := [<<"/bin/true">>, <<"mcp">>]}} = maps:get(<<"mcp">>, Content),
        ?assertEqual(nomatch, binary:match(iolist_to_binary(json:encode(Content)), Token)),
        ?assert(string:find(lists:last(Args), "Loom MCP tools") =/= nomatch),
        ?assertEqual({error, unauthorized}, loom_context:call(Token, <<"tools/list">>, #{})),
        {ok, _} = loom_adapter_claude:run(#{task_id => T#task.id}, Options),
        {ClaudeArgs, _, ClaudeToken} = erase(captured),
        ?assert(lists:member("--mcp-config", ClaudeArgs)),
        ?assert(lists:member("mcp__loom__loom_read_context", ClaudeArgs)),
        ?assertEqual({error, unauthorized}, loom_context:call(ClaudeToken, <<"tools/list">>, #{})),
        ?assertEqual({error, #{reason => mcp_configuration_failed}},
            loom_adapter_opencode:run(#{}, Options#{args => ["override"]})),
        ?assertEqual({error, #{reason => unsupported_mcp_configuration}},
            loom_adapter_antigravity:run(#{}, Options))
    after gen_server:stop(Service) end.

run(_Command, Args, #{env := Env}) ->
    Token = unicode:characters_to_binary(maps:get("LOOM_MCP_TOKEN", Env)),
    {ok, #{tools := Tools}} = loom_context:call(Token, <<"tools/list">>, #{}),
    ?assertEqual(4, length(Tools)), put(captured, {Args, Env, Token}),
    {ok, #{exit_status => 0, output => "done"}}.
