%% Opt-in MCP connection injection. No global config files are modified.
-module(loom_worker_mcp).
-export([run/5]).

run(_Adapter, Args, Options, Execute, false) -> Execute(Args, Options);
run(Adapter, Args, Options, Execute, #{command := Command})
  when (Adapter =:= loom_adapter_opencode orelse Adapter =:= loom_adapter_claude),
       (is_list(Command) orelse is_binary(Command)) ->
    case maps:find(execution_id, Options) of
        error -> {error, #{reason => mcp_execution_required}};
        {ok, Id} ->
            Ttl = maps:get(timeout_ms, Options, 300000),
            case valid_timeout(Ttl) andalso filelib:is_regular(Command) andalso filename:pathtype(Command) =:= absolute of
                false -> {error, #{reason => invalid_mcp_configuration}};
                true -> with_scope(Adapter, Args, Options, Execute, Command, Id, Ttl)
            end
    end;
run(_, _, _, _, _) -> {error, #{reason => unsupported_mcp_configuration}}.

valid_timeout(T) -> is_integer(T) andalso T > 0 andalso T =< 3600000.
with_scope(Adapter, Args, Options, Execute, Command, Id, Ttl) ->
    case loom_context:issue(Id, self(), Ttl) of
        {ok, Token} ->
            try
                Configured = try configure(Adapter, Args, Options, Command, Token) of
                    C -> {ok, C}
                catch error:_ -> {error, #{reason => mcp_configuration_failed}} end,
                case Configured of
                    {ok, {ConfiguredArgs, ConfiguredOptions}} -> Execute(ConfiguredArgs, ConfiguredOptions);
                    Error -> Error
                end
            after try loom_context:revoke(Token) catch _:_ -> ok end end;
        {error, Reason} -> {error, #{reason => Reason}}
    end.

configure(Adapter, Args, Options, Command, Token) ->
    %% Explicit args can discard task instructions: reject rather than silently alter them.
    false = maps:is_key(args, Options),
    Runtime = maps:get(runtime_options, Options, #{}),
    Env0 = maps:get(env, Runtime, #{}),
    Env = maps:from_list([{to_list(K), to_list(V)} || {K,V} <- case is_map(Env0) of
        true -> maps:to_list(Env0); false -> Env0 end]),
    Scoped = Env#{"LOOM_MCP_TOKEN" => binary_to_list(Token), "LOOM_NODE" => atom_to_list(node()),
                  "LOOM_COOKIE" => atom_to_list(erlang:get_cookie()),
                  "ERL_FLAGS" => maps:get("ERL_FLAGS", Env, os:getenv("ERL_FLAGS", "+S 2:2"))},
    Prompt = lists:last(Args) ++ "\nLoom MCP tools are available. Read shared context before starting. "
        "Publish relevant findings with a Git revision. Ask the operator about ambiguity. "
        "If a blocking question or blocker is pending, stop dependent work and finish your turn; "
        "Loom will hold the task and start a new execution after resolution. Pending is not approval.",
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
                      "--allowedTools", "mcp__loom__loom_read_context", "mcp__loom__loom_publish_finding",
                      "mcp__loom__loom_ask_question", "mcp__loom__loom_report_blocker"],
            {Prefix ++ WithPrompt, Options#{runtime_options => Runtime#{env => Scoped}}}
    end.
to_list(V) when is_binary(V) -> unicode:characters_to_list(V);
to_list(V) when is_list(V) -> V.
