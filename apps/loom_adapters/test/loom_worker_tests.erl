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
