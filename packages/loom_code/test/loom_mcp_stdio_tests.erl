-module(loom_mcp_stdio_tests).
-include_lib("eunit/include/eunit.hrl").

discovery_and_tool_result_test() ->
    Backend = fun(<<"tools/list">>, #{}) -> {ok, #{tools => [#{name => <<"loom_read_context">>}]}};
                 (<<"loom_read_context">>, #{}) -> {ok, #{items => []}} end,
    {#{error := _}, new} = loom_mcp_stdio:handle(request(1, <<"tools/list">>, #{}), new, Backend),
    {#{result := #{protocolVersion := <<"2025-11-25">>}}, initialized} =
        loom_mcp_stdio:handle(request(2, <<"initialize">>, init_params()), new, Backend),
    {none, ready} = loom_mcp_stdio:handle(#{<<"jsonrpc">> => <<"2.0">>,
        <<"method">> => <<"notifications/initialized">>}, initialized, Backend),
    {#{result := #{tools := [_]}}, ready} = loom_mcp_stdio:handle(request(3, <<"tools/list">>, #{}), ready, Backend),
    {#{result := #{tools := [_]}}, ready} = loom_mcp_stdio:handle(request(3, <<"tools/list">>, #{<<"_meta">> => #{}}), ready, Backend),
    {#{result := #{structuredContent := #{items := []}, isError := false}}, ready} =
        loom_mcp_stdio:handle(request(4, <<"tools/call">>, #{<<"name">> => <<"loom_read_context">>}), ready, Backend).

invalid_envelopes_and_tool_errors_test() ->
    Backend = fun(_,_) -> {error, unauthorized} end,
    lists:foreach(fun(R) ->
        {#{error := #{code := -32600}}, ready} = loom_mcp_stdio:handle(R, ready, Backend)
    end, [[], #{}, #{<<"jsonrpc">> => <<"2.0">>, <<"method">> => <<"ping">>, <<"id">> => #{}}]),
    {#{error := #{code := -32601}}, ready} = loom_mcp_stdio:handle(request(1, <<"unknown">>, #{}), ready, Backend),
    {#{error := #{code := -32602}}, ready} = loom_mcp_stdio:handle(request(1, <<"tools/list">>, []), ready, Backend),
    {#{result := #{isError := true}}, ready} = loom_mcp_stdio:handle(
        request(2, <<"tools/call">>, #{<<"name">> => <<"loom_read_context">>}), ready, Backend),
    {none, ready} = loom_mcp_stdio:handle(#{<<"jsonrpc">> => <<"2.0">>, <<"method">> => <<"notifications/cancelled">>}, ready, Backend),
    {#{error := #{code := -32001}}, ready} = loom_mcp_stdio:handle(request(3, <<"tools/list">>, #{}), ready,
        fun(_,_) -> error(disconnected) end).

request(Id, Method, Params) -> #{<<"jsonrpc">> => <<"2.0">>, <<"id">> => Id, <<"method">> => Method, <<"params">> => Params}.
init_params() -> #{<<"protocolVersion">> => <<"2025-11-25">>, <<"capabilities">> => #{},
                  <<"clientInfo">> => #{<<"name">> => <<"test">>, <<"version">> => <<"1">>}}.
