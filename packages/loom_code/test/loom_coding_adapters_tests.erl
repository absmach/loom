-module(loom_coding_adapters_tests).
-include_lib("eunit/include/eunit.hrl").
-export([run/3]).

adapters() ->
    [{loom_adapter_opencode, "opencode"}, {loom_adapter_claude, "claude"},
     {loom_adapter_codex, "codex"}, {loom_adapter_antigravity, "agy"},
     {loom_adapter_mistral, "vibe"}].

worker_contract_test_() ->
    [{atom_to_list(Adapter), fun() -> check_contract(Adapter, Command) end}
     || {Adapter, Command} <- adapters()].

check_contract(Adapter, Command) ->
    Title = <<"literal `cmd` $(cmd) ' quote\nsecond line">>,
    Package = #{task_id => <<"project/task">>, title => Title,
        description => <<"Implement the task">>, acceptance_criteria => [<<"Tests pass">>],
        branch => <<"loom/task">>, worktree => "/tmp/worktree with spaces"},
    Options = #{runtime => ?MODULE, model => <<"chosen/model">>,
        extra_args => ["--example-option", "literal value"], execution_id => <<"execution-1">>,
        timeout_ms => 1234, runtime_options => #{cwd => "/wrong", timeout_ms => 9999,
            env => #{"EXAMPLE" => "preserved"}, log_fun => fun(_) -> ok end}},
    {ok, Result} = Adapter:run(Package, Options),
    {Command, Args, RuntimeOptions} = erase(invocation),
    ?assertEqual(Adapter, maps:get(adapter, Result)),
    ?assertEqual(<<"project/task">>, maps:get(task_id, Result)),
    ?assertEqual(<<"loom/task">>, maps:get(branch, Result)),
    ?assertEqual(<<"chosen/model">>, maps:get(model, Result)),
    ?assertEqual(1234, maps:get(timeout_ms, RuntimeOptions)),
    ?assertEqual(<<"execution-1">>, maps:get(execution_id, RuntimeOptions)),
    ?assertEqual("/tmp/worktree with spaces", maps:get(cwd, RuntimeOptions)),
    ?assert(is_function(maps:get(log_fun, RuntimeOptions), 1)),
    Prompt = lists:last(Args),
    ?assert(string:find(Prompt, unicode:characters_to_list(Title)) =/= nomatch),
    ?assert(string:find(Prompt, "Tests pass") =/= nomatch),
    ?assert(string:find(Prompt, "Assigned Worktree:\n/tmp/worktree with spaces") =/= nomatch),
    ?assert(string:find(Prompt, "Assigned Branch:\nloom/task") =/= nomatch),
    ?assert(lists:member("literal value", Args)),
    case Adapter of
        loom_adapter_mistral ->
            Env = maps:from_list(maps:get(env, RuntimeOptions)),
            ?assertEqual("chosen/model", maps:get("VIBE_ACTIVE_MODEL", Env)),
            ?assertEqual("preserved", maps:get("EXAMPLE", Env)),
            ?assertNot(lists:member("--model", Args));
        _ -> ?assert(lists:member("chosen/model", Args))
    end,
    {ok, _} = Adapter:run(Package, #{runtime => ?MODULE, command => "wrapper",
        args => ["exact", "arguments"], extra_args => ["ignored"]}),
    {"wrapper", ["exact", "arguments"], _} = erase(invocation),
    Error = #{reason => timeout, timed_out => true, output => "partial", exit_status => timeout},
    put(runtime_result, {error, Error}),
    {error, Failure} = Adapter:run(Package, #{runtime => ?MODULE}),
    ?assertEqual(timeout, maps:get(reason, Failure)),
    ?assertEqual("partial", maps:get(output, Failure)),
    ?assertEqual(Adapter, maps:get(adapter, Failure)),
    erase(invocation).

headless_flags_test() ->
    ["run" | _] = loom_adapter_opencode:default_args(#{}),
    Claude = loom_adapter_claude:default_args(#{}),
    ?assert(lists:member("-p", Claude)),
    ?assert(lists:member("acceptEdits", Claude)),
    ["exec", "--sandbox", "workspace-write" | _] = loom_adapter_codex:default_args(#{}),
    ?assert(lists:member("-p", loom_adapter_antigravity:default_args(#{}))),
    ?assert(lists:member("--trust", loom_adapter_mistral:default_args(#{}))),
    lists:foreach(fun({Adapter, _}) ->
        Args = Adapter:default_args(#{}),
        ?assertNot(lists:member("--dangerously-skip-permissions", Args)),
        ?assertNot(lists:member("--dangerously-bypass-approvals-and-sandbox", Args)),
        ?assertNot(lists:member("--auto-approve", Args))
    end, adapters()).

structured_failures_test_() ->
    [{atom_to_list(Adapter), fun() ->
        put(runtime_result, {ok, #{exit_status => 0, output => "diagnostic\n" ++ Json}}),
        {error, Result} = Adapter:run(#{}, #{runtime => ?MODULE}),
        ?assertEqual(agent_reported_error, maps:get(reason, Result)),
        ?assertEqual(0, maps:get(exit_status, Result)),
        erase(invocation)
    end} || {Adapter, Json} <- [
        {loom_adapter_claude, "{\"is_error\":true,\"result\":\"failed\"}"},
        {loom_adapter_codex, "{\"type\":\"turn.failed\",\"error\":{\"message\":\"failed\"}}"},
        {loom_adapter_opencode, "{\"type\":\"error\",\"error\":{\"name\":\"APIError\"}}"},
        {loom_adapter_antigravity, "{\"status\":\"WAITING\",\"response\":\"\"}"},
        {loom_adapter_antigravity, "{\"status\":\"SUCCESS\",\"denied_actions\":[{\"action\":\"command\"}]}"},
        {loom_adapter_mistral, "[{\"type\":\"callback\",\"state\":{\"output\":{\"type\":\"approval\",\"decision\":{\"type\":\"deny\"}}}}]"}
    ]].

codex_automatic_review_avoids_conflicting_sandbox_flag_test() ->
    Args = loom_adapter_codex:default_args(#{}, #{extra_args => ["--approve-for-me"]}),
    ?assert(lists:member("--approve-for-me", Args)),
    ?assertNot(lists:member("--sandbox", Args)),
    ?assertNot(lists:member("--dangerously-bypass-approvals-and-sandbox", Args)).

antigravity_registers_task_worktree_before_additional_directories_test() ->
    Args = loom_adapter_antigravity:default_args(
        #{worktree => <<"/tmp/task worktree">>, branch => <<"loom/task">>},
        #{extra_args => ["--add-dir", "/tmp/repo/.git"]}),
    ?assertMatch(["--output-format", "json", "--add-dir", "/tmp/task worktree",
        "--add-dir", "/tmp/repo/.git", "-p", _], Args).

mistral_model_overrides_list_env_test() ->
    {ok, _} = loom_adapter_mistral:run(#{}, #{runtime => ?MODULE, model => "local",
        runtime_options => #{env => [{<<"VIBE_ACTIVE_MODEL">>, "old"}, {"KEEP", "yes"}]}}),
    {_, _, #{env := Env}} = erase(invocation),
    ?assertEqual([{"VIBE_ACTIVE_MODEL", "local"}, {"KEEP", "yes"}], Env).

run(Command, Args, Options) ->
    put(invocation, {Command, Args, Options}),
    case erase(runtime_result) of
        undefined -> {ok, #{exit_status => 0, output => "done"}};
        Result -> Result
    end.
