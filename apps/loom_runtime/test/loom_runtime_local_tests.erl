-module(loom_runtime_local_tests).

-include_lib("eunit/include/eunit.hrl").

captures_successful_output_test() ->
    {ok, Result} = loom_runtime_local:run("sh", ["-c", "printf hello"], #{}),
    ?assert(is_binary(maps:get(execution_id, Result))),
    ?assertEqual(0, maps:get(exit_status, Result)),
    ?assertEqual("hello", maps:get(output, Result)),
    ?assertEqual(false, maps:get(timed_out, Result)),
    ?assert(is_integer(maps:get(started_at, Result))),
    ?assert(is_integer(maps:get(finished_at, Result))),
    ?assertEqual(node(), maps:get(node, Result)),
    ?assert(is_integer(maps:get(os_pid, Result))).

uses_supplied_execution_identity_test() ->
    {ok, Result} = loom_runtime_local:run("sh", ["-c", "true"], #{execution_id => <<"exec-known">>}),
    ?assertEqual(<<"exec-known">>, maps:get(execution_id, Result)).

returns_structured_nonzero_error_test() ->
    {error, Result} = loom_runtime_local:run("sh", ["-c", "printf nope; exit 7"], #{}),
    ?assertEqual(7, maps:get(exit_status, Result)),
    ?assertEqual("nope", maps:get(output, Result)),
    ?assertEqual(nonzero_exit, maps:get(reason, Result)).

respects_working_directory_test() ->
    Cwd = make_tmp_dir(),
    ok = file:write_file(filename:join(Cwd, "marker.txt"), <<"marker">>),
    {ok, Result} = loom_runtime_local:run("sh", ["-c", "pwd; cat marker.txt"], #{cwd => Cwd}),
    ?assert(string:find(maps:get(output, Result), Cwd) =/= nomatch),
    ?assert(string:find(maps:get(output, Result), "marker") =/= nomatch).

passes_environment_test() ->
    {ok, Result} = loom_runtime_local:run("sh", ["-c", "printf $LOOM_RUNTIME_TEST"], #{
        env => #{"LOOM_RUNTIME_TEST" => "present"}
    }),
    ?assertEqual("present", maps:get(output, Result)).

streams_output_test() ->
    TestPid = self(),
    {ok, _Result} = loom_runtime_local:run("sh", ["-c", "printf streamed"], #{
        log_fun => fun(Data) -> TestPid ! {log, Data} end
    }),
    receive
        {log, Data} -> ?assertEqual(<<"streamed">>, Data)
    after 1000 ->
        ?assert(false)
    end.

times_out_test() ->
    {error, Result} = loom_runtime_local:run("sh", ["-c", "sleep 1"], #{timeout_ms => 25}),
    ?assertEqual(timeout, maps:get(reason, Result)),
    ?assertEqual(true, maps:get(timed_out, Result)).

missing_executable_test() ->
    {error, Result} = loom_runtime_local:run("loom-definitely-missing-command", [], #{}),
    ?assertEqual(executable_not_found, maps:get(reason, Result)).

make_tmp_dir() ->
    Dir = filename:join("/tmp", "loom-runtime-" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_dir(filename:join(Dir, ".keep")),
    Dir.
