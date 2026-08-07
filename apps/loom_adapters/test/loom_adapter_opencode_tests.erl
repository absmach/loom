-module(loom_adapter_opencode_tests).

-include_lib("eunit/include/eunit.hrl").

build_prompt_includes_task_package_test() ->
    Prompt = loom_adapter_opencode:build_prompt(#{
        title => <<"Add health endpoint">>,
        description => <<"Expose service health.">>,
        acceptance_criteria => [<<"GET /health returns 200">>],
        expected_files => [<<"src/health.erl">>]
    }),
    ?assert(string:find(Prompt, "Add health endpoint") =/= nomatch),
    ?assert(string:find(Prompt, "GET /health returns 200") =/= nomatch),
    ?assert(string:find(Prompt, "src/health.erl") =/= nomatch).

default_args_match_headless_cli_test() ->
    Package = #{title => <<"Update fixture">>},
    ["run", Prompt] = loom_adapter_opencode:default_args(Package),
    ?assert(string:find(Prompt, "Update fixture") =/= nomatch).

run_delegates_to_runtime_test() ->
    Worktree = make_tmp_dir(),
    Package = #{task_id => <<"task-1">>, branch => <<"loom/task-1">>, worktree => Worktree},
    {ok, Result} = loom_adapter_opencode:run(Package, #{
        command => "sh",
        args => ["-c", "printf $PWD"],
        timeout_ms => 1000
    }),
    ?assertEqual(<<"task-1">>, maps:get(task_id, Result)),
    ?assertEqual(loom_adapter_opencode, maps:get(adapter, Result)),
    ?assertEqual(Worktree, maps:get(output, Result)).

run_preserves_error_context_test() ->
    Package = #{task_id => <<"task-2">>},
    {error, Result} = loom_adapter_opencode:run(Package, #{
        command => "sh",
        args => ["-c", "exit 4"]
    }),
    ?assertEqual(4, maps:get(exit_status, Result)),
    ?assertEqual(nonzero_exit, maps:get(reason, Result)),
    ?assertEqual(<<"task-2">>, maps:get(task_id, Result)).

make_tmp_dir() ->
    Dir = filename:join("/tmp", "loom-adapter-" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_dir(filename:join(Dir, ".keep")),
    Dir.
