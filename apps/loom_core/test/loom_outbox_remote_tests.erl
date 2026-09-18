-module(loom_outbox_remote_tests).
-include_lib("eunit/include/eunit.hrl").

sender_restart_test_() -> {timeout, 30, fun() ->
    Dir = filename:join("/tmp", "loom-outbox-remote-" ++ integer_to_list(erlang:system_time(nanosecond))),
    ok = filelib:ensure_dir(filename:join(Dir, "sentinel")),
    try loom_effects_remote_tests:with_receiver(filename:join(Dir, "receiver"), fun(Port) ->
        lists:foreach(fun(Mode) ->
            Child = open_port({spawn_executable, os:find_executable("erl")},
                [binary, exit_status, stderr_to_stdout, {args, ["+S", "2:2", "-noshell", "-pa",
                    filename:dirname(code:which(loom_outbox_mnesia)),
                    filename:dirname(code:which(loom_outbox_crash_fixture)),
                    "-s", "loom_outbox_crash_fixture", "run", "-extra", filename:join(Dir, "sender"),
                    integer_to_list(Port), Mode]}]),
            ?assertEqual({0, <<>>}, loom_effects_remote_tests:child_result(Child, <<>>))
        end, ["queue", "lose", "recover", "verify"])
    end) after file:del_dir_r(Dir) end
end}.
