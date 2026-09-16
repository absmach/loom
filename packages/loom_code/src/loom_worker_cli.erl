%% Common process contract for coding CLIs. CLI-specific flags stay in adapters.
-module(loom_worker_cli).
-export([run/5, model_args/1, model_env/2]).

run(Adapter, DefaultCommand, DefaultArgs, Package, Options) ->
    Execute = fun(Args, Opts) -> execute(Adapter, DefaultCommand, Args, Package, Opts) end,
    loom_worker_mcp:run(Adapter, DefaultArgs, Options, Execute, maps:get(mcp, Options, false)).

execute(Adapter, DefaultCommand, DefaultArgs, Package, Options) ->
    Runtime = maps:get(runtime, Options, loom_runtime),
    Result = Runtime:run(maps:get(command, Options, DefaultCommand),
        maps:get(args, Options, DefaultArgs), runtime_options(Package, Options)),
    {Status, Details} = Result,
    Enriched = Details#{
        task_id => maps:get(task_id, Package, undefined),
        branch => maps:get(branch, Package, undefined),
        worktree => maps:get(worktree, Package, undefined),
        adapter => Adapter
    },
    Metadata = case maps:find(model, Options) of
        {ok, Model} -> Enriched#{model => Model};
        error -> Enriched
    end,
    case Status of
        error -> {error, Metadata};
        ok -> check_output(Adapter, Metadata)
    end.

model_args(Options) ->
    case maps:find(model, Options) of
        {ok, Model} -> ["--model", to_list(Model)];
        error -> []
    end.

model_env(Name, Options) ->
    case maps:find(model, Options) of
        error -> Options;
        {ok, Model} ->
            Runtime = maps:get(runtime_options, Options, #{}),
            Env0 = maps:get(env, Runtime, #{}),
            Env = case is_map(Env0) of true -> maps:to_list(Env0); false -> Env0 end,
            Rest = [{K, V} || {K, V} <- Env, to_list(K) =/= Name],
            Options#{runtime_options => Runtime#{env => [{Name, to_list(Model)} | Rest]}}
    end.

runtime_options(Package, Options) ->
    Initial = maps:get(runtime_options, Options, #{}),
    WithId = copy(execution_id, Options, Initial),
    WithTimeout = copy(timeout_ms, Options, WithId),
    case maps:get(worktree, Package, undefined) of
        undefined -> WithTimeout;
        Worktree -> WithTimeout#{cwd => Worktree}
    end.

copy(Key, Source, Target) ->
    case maps:find(Key, Source) of
        {ok, Value} -> Target#{Key => Value};
        error -> Target
    end.

%% Some CLIs emit structured failures even when the process exits successfully.
%% Keep the original output as evidence, including when stderr accompanies JSON.
check_output(Adapter, #{output := Output} = Result) ->
    Binary = unicode:characters_to_binary(Output),
    Documents = case decode(Binary) of
        {ok, Document} -> [Document];
        error -> [D || Line <- binary:split(Binary, <<"\n">>, [global]),
                      {ok, D} <- [decode(Line)]]
    end,
    case lists:any(fun(D) -> failed(Adapter, D) end, Documents) of
        true -> {error, Result#{reason => agent_reported_error}};
        false -> {ok, Result}
    end;
check_output(_Adapter, Result) -> {ok, Result}.

decode(Binary) ->
    try {ok, json:decode(Binary)} catch error:_ -> error end.

failed(loom_adapter_claude, #{<<"is_error">> := true}) -> true;
failed(loom_adapter_codex, #{<<"type">> := <<"turn.failed">>}) -> true;
failed(loom_adapter_opencode, #{<<"type">> := <<"error">>}) -> true;
failed(loom_adapter_antigravity, #{<<"denied_actions">> := [_ | _]}) -> true;
failed(loom_adapter_antigravity, #{<<"status">> := Status}) -> Status =/= <<"SUCCESS">>;
failed(loom_adapter_mistral, Entries) when is_list(Entries) ->
    lists:any(fun(Entry) -> failed(loom_adapter_mistral, Entry) end, Entries);
failed(loom_adapter_mistral, #{<<"type">> := <<"callback">>,
    <<"state">> := #{<<"output">> := #{<<"type">> := <<"approval">>,
        <<"decision">> := #{<<"type">> := <<"deny">>}}}}) -> true;
failed(_, _) -> false.

to_list(Value) when is_binary(Value) -> unicode:characters_to_list(Value);
to_list(Value) when is_atom(Value) -> atom_to_list(Value);
to_list(Value) when is_list(Value) -> Value.
