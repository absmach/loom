%% MCP 2025-11-25 stdio bridge. No model or independent workflow state.
-module(loom_mcp_stdio).
-export([run/0, handle/3]).

run() ->
    ok = logger:set_primary_config(level, emergency),
    ok = io:setopts(standard_io, [binary, {encoding, unicode}]),
    case os:getenv("LOOM_MCP_TOKEN") of
        false -> io:put_chars(standard_error, "Missing Loom scope (LOOM_MCP_TOKEN).\n"), halt(1);
        Token ->
            Backend = case os:getenv("LOOM_MCP_CONTEXT_PID") of
                Route when Route =:= false; Route =:= "default" -> fun(Name, Args) -> loom_cli_rpc:mcp_call(unicode:characters_to_binary(Token), Name, Args) end;
                ContextPid -> fun(Name, Args) -> loom_cli_rpc:mcp_call(unicode:characters_to_binary(ContextPid),
                    unicode:characters_to_binary(Token), Name, Args) end
            end,
            loop(new, Backend)
    end.

loop(State, Backend) ->
    case read_line([], 0) of
        eof -> ok;
        too_large -> emit(error(null, -32600, <<"Request exceeds 65536 bytes">>));
        {ok, Line} ->
            {Response, Next} = try json:decode(Line) of
                Request -> handle(Request, State, Backend)
            catch error:_ -> {error(null, -32700, <<"Parse error">>), State} end,
            emit(Response), loop(Next, Backend)
    end.
read_line(Acc, Size) ->
    case io:get_chars(standard_io, "", 1) of
        eof -> eof;
        <<"\n">> -> {ok, iolist_to_binary(lists:reverse(Acc))};
        B when is_binary(B), Size + byte_size(B) =< 65536 -> read_line([B|Acc], Size + byte_size(B));
        _ -> too_large
    end.
emit(none) -> ok;
emit(Response) -> io:put_chars([json:encode(Response), "\n"]).

handle(#{<<"jsonrpc">> := <<"2.0">>, <<"method">> := <<"notifications/initialized">>} = R, initialized, _)
  when not is_map_key(<<"id">>, R) -> {none, ready};
handle(#{<<"jsonrpc">> := <<"2.0">>, <<"method">> := Method} = R, State, Backend) when is_binary(Method) ->
    case maps:find(<<"id">>, R) of
        error -> {none, State};
        {ok, Id} when is_integer(Id); is_binary(Id) ->
            Params = maps:get(<<"params">>, R, #{}),
            case is_map(Params) of
                true -> request(Method, Id, Params, State, Backend);
                false -> {error(Id, -32602, <<"Invalid params">>), State}
            end;
        _ -> {error(null, -32600, <<"Invalid request id">>), State}
    end;
handle(_, State, _) -> {error(null, -32600, <<"Invalid request">>), State}.

request(<<"initialize">>, Id, #{<<"protocolVersion">> := V, <<"capabilities">> := Caps,
                               <<"clientInfo">> := Info}, new, _) when is_binary(V), is_map(Caps), is_map(Info) ->
    {ok(Id, #{protocolVersion => <<"2025-11-25">>, capabilities => #{tools => #{}},
              serverInfo => #{name => <<"loom">>, version => <<"0.1.0">>},
              instructions => <<"Use Loom for scoped context and clarification. Pending requests are not approval.">>}), initialized};
request(<<"ping">>, Id, _, State, _) -> {ok(Id, #{}), State};
request(_, Id, _, State, _) when State =/= ready ->
    {error(Id, -32000, <<"Initialize the connection first">>), State};
request(<<"tools/list">>, Id, Params, State, Backend) ->
    case map_size(maps:remove(<<"_meta">>, Params)) of
        0 -> case invoke(Backend, <<"tools/list">>, #{}) of
            {ok, Tools} -> {ok(Id, Tools), State};
            {error, Reason} -> {error(Id, -32001, message(Reason)), State}
        end;
        _ -> {error(Id, -32602, <<"No tool-list cursor is supported">>), State}
    end;
request(<<"tools/call">>, Id, #{<<"name">> := Name} = Params, State, Backend) when is_binary(Name) ->
    case invoke(Backend, Name, maps:get(<<"arguments">>, Params, #{})) of
        {ok, Data} ->
            {ok(Id, #{content => [#{type => <<"text">>, text => iolist_to_binary(json:encode(Data))}],
                      structuredContent => Data, isError => false}), State};
        {error, Reason} ->
            {ok(Id, #{content => [#{type => <<"text">>, text => message(Reason)}], isError => true}), State}
    end;
request(<<"tools/call">>, Id, _, State, _) -> {error(Id, -32602, <<"Tool name required">>), State};
request(_, Id, _, State, _) -> {error(Id, -32601, <<"Method not found">>), State}.

invoke(Backend, Name, Args) ->
    try Backend(Name, Args) catch _:_ -> {error, service_unavailable} end.
message(Reason) when is_atom(Reason) -> atom_to_binary(Reason);
message(_) -> <<"service_unavailable">>.
ok(Id, Result) -> #{jsonrpc => <<"2.0">>, id => Id, result => Result}.
error(Id, Code, Message) -> #{jsonrpc => <<"2.0">>, id => Id, error => #{code => Code, message => Message}}.
