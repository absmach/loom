%% Per-process MCP configuration shared by planning and worker adapters.
-module(loom_mcp_config).
-export([configure/7]).

configure(Adapter, Args, Options, Command, Token, Tools, Suffix) ->
    %% Explicit args can discard task instructions: reject rather than silently alter them.
    false = maps:is_key(args, Options),
    Runtime = maps:get(runtime_options, Options, #{}),
    Env0 = maps:get(env, Runtime, #{}),
    Env = maps:from_list([{to_list(K), to_list(V)} || {K,V} <- case is_map(Env0) of
        true -> maps:to_list(Env0); false -> Env0 end]),
    Scoped0 = Env#{"LOOM_MCP_TOKEN" => binary_to_list(Token), "LOOM_NODE" => atom_to_list(node()),
                  "LOOM_COOKIE" => atom_to_list(erlang:get_cookie()),
                  "ERL_FLAGS" => maps:get("ERL_FLAGS", Env, os:getenv("ERL_FLAGS", "+S 2:2"))},
    %% Route to the exact context process which issued this capability. A
    %% restart invalidates the route and token together; never fall back to the
    %% standalone service when a scoped route is stale.
    Scoped = case maps:find(context_server, Options) of
        {ok, ContextServer} -> Scoped0#{"LOOM_MCP_CONTEXT_PID" => pid_to_list(loom_code_services:resolve(ContextServer))};
        error -> Scoped0#{"LOOM_MCP_CONTEXT_PID" => "default"}
    end,
    Prompt = lists:last(Args) ++ "\n" ++ Suffix,
    WithPrompt = lists:droplast(Args) ++ [Prompt],
    case Adapter of
        loom_adapter_opencode ->
            Existing = maps:get("OPENCODE_CONFIG_CONTENT", Env, os:getenv("OPENCODE_CONFIG_CONTENT", "{}")),
            Config = json:decode(unicode:characters_to_binary(Existing)),
            Servers = maps:get(<<"mcp">>, Config, #{}),
            false = maps:is_key(<<"loom">>, Servers),
            Server = #{type => <<"local">>, command => [unicode:characters_to_binary(Command), <<"mcp">>],
                       enabled => true, timeout => 15000},
            Content = Config#{<<"mcp">> => Servers#{<<"loom">> => Server}},
            NewEnv = Scoped#{"OPENCODE_CONFIG_CONTENT" => binary_to_list(iolist_to_binary(json:encode(Content)))},
            {WithPrompt, Options#{runtime_options => Runtime#{env => NewEnv}}};
        loom_adapter_claude ->
            Config = #{mcpServers => #{loom => #{command => unicode:characters_to_binary(Command), args => [<<"mcp">>]}}},
            Prefix = ["--mcp-config", binary_to_list(iolist_to_binary(json:encode(Config))),
                      "--allowedTools"] ++ ["mcp__loom__" ++ to_list(Name) || Name <- Tools],
            {Prefix ++ WithPrompt, Options#{runtime_options => Runtime#{env => Scoped}}}
    end.
to_list(V) when is_binary(V) -> unicode:characters_to_list(V);
to_list(V) when is_list(V) -> V.
