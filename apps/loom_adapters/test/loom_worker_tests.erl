-module(loom_worker_tests).

-include_lib("eunit/include/eunit.hrl").

-export([run/2]).

worker_collects_adapter_result_test() ->
    ensure_worker_sup(),
    {ok, Pid} = loom_worker_sup:start_worker(?MODULE, #{task_id => <<"worker-task">>}, #{
        result => {ok, #{summary => "done"}}
    }),
    ?assertEqual({ok, #{summary => "done"}}, wait_for_result(Pid, 20)).

worker_can_be_cancelled_test() ->
    ensure_worker_sup(),
    {ok, Pid} = loom_worker_sup:start_worker(?MODULE, #{}, #{delay_ms => 1000}),
    Ref = monitor(process, Pid),
    ok = loom_worker_sup:stop_worker(Pid),
    receive
        {'DOWN', Ref, process, Pid, shutdown} -> ok
    after 1000 ->
        ?assert(false)
    end.

worker_cancellation_reaps_os_process_test() ->
    ensure_worker_sup(),
    Parent = self(),
    {ok, Pid} = loom_worker_sup:start_worker(?MODULE, #{}, #{
        command => "sh", args => ["-c", "sleep 60 & printf '%s %s' \"$$\" \"$!\"; wait"],
        log_fun => fun(Data) -> Parent ! {os_pids, Data} end
    }),
    try
        OsPids = receive
            {os_pids, Data} -> [binary_to_integer(P) || P <- binary:split(Data, <<" ">>, [global])]
        after 2000 -> error(worker_not_started)
        end,
        ok = loom_worker_sup:stop_worker(Pid),
        %% Regular supervisor cancellation returns only after reaping, so the
        %% scheduler can safely release capacity and dispatch a replacement.
        lists:foreach(fun(OsPid) ->
            ?assertNot(filelib:is_dir("/proc/" ++ integer_to_list(OsPid)))
        end, OsPids)
    after
        loom_worker_sup:stop_worker(Pid)
    end.

run(_TaskPackage, #{command := Command, args := Args} = Options) ->
    loom_runtime_local:run(Command, Args, Options);
run(_TaskPackage, Options) ->
    case maps:get(delay_ms, Options, undefined) of
        undefined -> ok;
        Delay -> timer:sleep(Delay)
    end,
    maps:get(result, Options, {ok, #{}}).

ensure_worker_sup() ->
    case whereis(loom_worker_sup) of
        undefined ->
            {ok, Pid} = loom_worker_sup:start_link(),
            unlink(Pid),
            ok;
        _Pid ->
            ok
    end.

wait_for_result(_Pid, 0) ->
    timeout;
wait_for_result(Pid, Attempts) ->
    case loom_worker:result(Pid) of
        pending ->
            timer:sleep(5),
            wait_for_result(Pid, Attempts - 1);
        Result ->
            Result
    end.

worker_output_limit_is_an_error_test() ->
    {error, Result} = loom_worker_cli:run(loom_adapter_claude, "sh", [], #{}, #{
        args => ["-c", "printf '{\"is_error\":false}'; yes x"],
        runtime_options => #{max_output_bytes => 100, timeout_ms => 1000}
    }),
    ?assertEqual(output_limit, maps:get(reason, Result)),
    ?assertEqual(true, maps:get(output_truncated, Result)),
    ?assertEqual(100, maps:get(output_bytes, Result)).
