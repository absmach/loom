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
    case loom_context:issue(loom_code_services:context(Options), Id, self(), Ttl) of
        {ok, Token} ->
            try
                Configured = try configure(Adapter, Args, Options, Command, Token) of
                    C -> {ok, C}
                catch error:_ -> {error, #{reason => mcp_configuration_failed}} end,
                case Configured of
                    {ok, {ConfiguredArgs, ConfiguredOptions}} -> Execute(ConfiguredArgs, ConfiguredOptions);
                    Error -> Error
                end
            after try loom_context:revoke(loom_code_services:context(Options), Token) catch _:_ -> ok end end;
        {error, Reason} -> {error, #{reason => Reason}}
    end.

configure(Adapter, Args, Options, Command, Token) ->
    Tools = [<<"loom_read_context">>, <<"loom_publish_finding">>,
             <<"loom_ask_question">>, <<"loom_report_blocker">>],
    Suffix = "Loom MCP tools are available. Read shared context before starting. "
        "Publish relevant findings with a Git revision. For blocking technical questions about existing code or "
        "the objective, ask with recipient planner. Use recipient operator for permissions, product choices or scope changes. "
        "If a blocking question or blocker is pending, stop dependent work and finish your turn; "
        "Loom will hold the task and start a new execution after resolution. Pending is not approval.",
    loom_mcp_config:configure(Adapter, Args, Options, Command, Token, Tools, Suffix).
