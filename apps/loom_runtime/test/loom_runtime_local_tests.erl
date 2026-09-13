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

headless_command_receives_stdin_eof_test() ->
    %% OpenCode/Codex consume piped stdin even when a prompt is in argv.
    %% Keeping the input pipe open used to stall them until timeout.
    {ok, Result} = loom_runtime_local:run("sh", ["-c", "cat; printf stdin_closed"],
        #{timeout_ms => 1000}),
    ?assertEqual("stdin_closed", maps:get(output, Result)),
    ?assertEqual(false, maps:get(timed_out, Result)).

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

working_directory_overrides_inherited_pwd_test() ->
    Cwd = make_tmp_dir(),
    %% Unlike a shell, env does not repair PWD itself.
    {ok, Result} = loom_runtime_local:run("env", [], #{cwd => Cwd,
        env => #{"PWD" => "/wrong", "LOOM_RUNTIME_TEST" => "preserved"}}),
    Lines = string:split(maps:get(output, Result), "\n", all),
    ?assert(lists:member("PWD=" ++ Cwd, Lines)),
    ?assert(lists:member("LOOM_RUNTIME_TEST=preserved", Lines)),
    ?assertNot(lists:member("PWD=/wrong", Lines)).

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

reports_guard_pid_test() ->
    TestPid = self(),
    {ok, _Result} = loom_runtime_local:run("sh", ["-c", "printf ok"], #{
        guard_pid_fun => fun(Pid) -> TestPid ! {guard_pid, Pid} end
    }),
    receive
        {guard_pid, Pid} -> ?assert(is_integer(Pid))
    after 1000 ->
        ?assert(false)
    end.

os_process_alive_reports_live_and_reaped_pids_test() ->
    ?assert(loom_runtime_local:os_process_alive(list_to_integer(os:getpid()))),
    TestPid = self(),
    {ok, _Result} = loom_runtime_local:run("sh", ["-c", "printf ok"], #{
        guard_pid_fun => fun(Pid) -> TestPid ! {guard_pid, Pid} end
    }),
    GuardPid = receive {guard_pid, Pid} -> Pid after 1000 -> error(guard_pid_not_reported) end,
    wait_process_gone(GuardPid, 200).

wait_process_gone(Pid, 0) -> ?assertNot(loom_runtime_local:os_process_alive(Pid));
wait_process_gone(Pid, Attempts) ->
    case loom_runtime_local:os_process_alive(Pid) of
        false -> ok;
        true -> timer:sleep(10), wait_process_gone(Pid, Attempts - 1)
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

output_limit_fails_closed_test() ->
    Parent = self(),
    {error, Result} = loom_runtime_local:run("sh", ["-c", "yes x"],
        #{max_output_bytes => 1025, timeout_ms => 1000,
          log_fun => fun(Data) -> Parent ! {limited_log, Data} end}),
    ?assertEqual(output_limit, maps:get(reason, Result)),
    ?assertEqual(true, maps:get(output_truncated, Result)),
    ?assertEqual(1025, maps:get(output_bytes, Result)),
    ?assertEqual(1025, length(maps:get(output, Result))),
    ?assertEqual(1025, collect_log_bytes(0)).

collect_log_bytes(N) ->
    receive {limited_log, Data} -> collect_log_bytes(N + byte_size(Data))
    after 0 -> N end.

exact_output_limit_succeeds_test() ->
    {ok, Result} = loom_runtime_local:run("sh", ["-c", "printf 12345"],
        #{max_output_bytes => 5}),
    ?assertEqual(false, maps:get(output_truncated, Result)),
    ?assertEqual(5, maps:get(output_bytes, Result)).

command_status_is_not_a_guard_error_test() ->
    {error, Result} = loom_runtime_local:run("sh", ["-c", "exit 124"], #{}),
    ?assertEqual(nonzero_exit, maps:get(reason, Result)),
    ?assertEqual(124, maps:get(exit_status, Result)),
    ?assertEqual(false, maps:get(timed_out, Result)).

output_limit_cleans_detached_descendants_test() ->
    Marker = filename:join(make_tmp_dir(), "pids"),
    {error, Result} = loom_runtime_local:run("sh", ["-c", tree_command("yes x"), "sh", Marker],
        #{max_output_bytes => 64, timeout_ms => 2000}),
    ?assertEqual(output_limit, maps:get(reason, Result)),
    assert_gone(read_pids(Marker)),
    file:delete(Marker).

invalid_output_is_safe_text_test() ->
    {ok, Result} = loom_runtime_local:run("sh", ["-c", "printf '\\377a\\342'"], #{}),
    ?assertEqual([16#fffd, $a, 16#fffd], maps:get(output, Result)).

invalid_limits_do_not_launch_test() ->
    lists:foreach(fun(Options) ->
        ?assertEqual({error, #{reason => invalid_runtime_limits}},
            loom_runtime_local:run("sh", ["-c", "exit 99"], Options))
    end, [#{max_output_bytes => 0}, #{max_output_bytes => infinity},
        #{max_output_bytes => 16777217}, #{timeout_ms => 0}, #{timeout_ms => -1}]).

command_exit_cleans_detached_descendants_test() ->
    Marker = filename:join(make_tmp_dir(), "pids"),
    {ok, _} = loom_runtime_local:run("sh", ["-c", tree_command("exit 0"), "sh", Marker],
        #{timeout_ms => 2000}),
    assert_gone(read_pids(Marker)),
    file:delete(Marker).

timeout_cleans_detached_descendants_test() ->
    Marker = filename:join(make_tmp_dir(), "pids"),
    {error, Result} = loom_runtime_local:run("sh", ["-c", tree_command("wait"), "sh", Marker],
        #{timeout_ms => 300}),
    ?assertEqual(timeout, maps:get(reason, Result)),
    assert_gone(read_pids(Marker)),
    file:delete(Marker).

owner_death_cleans_detached_descendants_test() ->
    Marker = filename:join(make_tmp_dir(), "pids"),
    Parent = self(),
    {Pid, Ref} = spawn_monitor(fun() ->
        loom_runtime_local:run("sh", ["-c", tree_command("wait"), "sh", Marker],
            #{log_fun => fun(_) -> Parent ! {ready, self()}, receive never -> ok end end})
    end),
    try
        receive {ready, Pid} -> ok after 2000 -> error(command_not_ready) end,
        Pids = read_pids(Marker),
        exit(Pid, kill),
        receive {'DOWN', Ref, process, Pid, killed} -> ok after 2000 -> error(owner_alive) end,
        wait_gone(Pids, 200)
    after
        exit(Pid, kill),
        file:delete(Marker)
    end.

slow_logging_has_bounded_mailbox_and_independent_timeout_test() ->
    Marker = filename:join(make_tmp_dir(), "pids"),
    Parent = self(),
    {Pid, Ref} = spawn_monitor(fun() ->
        Result = loom_runtime_local:run("sh", ["-c", tree_command("yes x"), "sh", Marker],
            #{timeout_ms => 300, log_fun => fun(_) ->
                Parent ! {blocked, self()}, receive resume -> ok end
            end}),
        Parent ! {runtime_result, Result}
    end),
    try
        receive {blocked, Pid} -> ok after 2000 -> error(command_not_ready) end,
        wait_gone(read_pids(Marker), 200),
        {message_queue_len, N} = process_info(Pid, message_queue_len),
        ?assert(N =< 3),
        Pid ! resume,
        receive
            {runtime_result, {error, Result}} -> ?assertEqual(timeout, maps:get(reason, Result))
        after 2000 -> error(runtime_not_finished)
        end,
        receive {'DOWN', Ref, process, Pid, normal} -> ok after 2000 -> error(owner_alive) end
    after
        exit(Pid, kill),
        file:delete(Marker)
    end.

tree_command(End) ->
    %% Session detachment escapes process-group-only cancellation. Both the
    %% detached shell and its child must disappear, including their zombies.
    "setsid sh -c 'trap \"\" TERM; sleep 60 & "
    "printf \"%s %s\\n\" \"$$\" \"$!\" > \"$1\"; wait' sh \"$1\" & "
    "while [ ! -s \"$1\" ]; do sleep 0.01; done; printf ready; " ++ End.

read_pids(Marker) ->
    {ok, Data} = file:read_file(Marker),
    [list_to_integer(P) || P <- string:lexemes(binary_to_list(Data), " \n")].

assert_gone(Pids) ->
    ?assert(length(Pids) >= 2),
    lists:foreach(fun(Pid) -> ?assertNot(filelib:is_dir("/proc/" ++ integer_to_list(Pid))) end, Pids).

wait_gone(Pids, 0) -> assert_gone(Pids);
wait_gone(Pids, Attempts) ->
    case lists:any(fun(Pid) -> filelib:is_dir("/proc/" ++ integer_to_list(Pid)) end, Pids) of
        false -> assert_gone(Pids);
        true -> timer:sleep(10), wait_gone(Pids, Attempts - 1)
    end.
