%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

-module(loom_job_sup_tests).

-include_lib("eunit/include/eunit.hrl").

job_runs_and_reports_result_test() ->
    {ok, Sup} = loom_job_sup:start_link(unregistered),
    Parent = self(),
    {ok, Pid} = loom_job_sup:start_job(Sup, fun() -> Parent ! {done, self()} end),
    receive
        {done, Pid} -> ok
    after 1000 ->
        ?assert(false)
    end,
    unlink(Sup),
    exit(Sup, shutdown).

killing_the_supervisor_kills_an_in_flight_job_test() ->
    {ok, Sup} = loom_job_sup:start_link(unregistered),
    {ok, Pid} = loom_job_sup:start_job(Sup, fun() -> receive never -> ok end end),
    Ref = monitor(process, Pid),
    unlink(Sup),
    exit(Sup, kill),
    receive
        {'DOWN', Ref, process, Pid, _Reason} -> ok
    after 1000 ->
        ?assert(false)
    end.

independent_jobs_do_not_interfere_test() ->
    {ok, Sup} = loom_job_sup:start_link(unregistered),
    Parent = self(),
    {ok, Pid1} = loom_job_sup:start_job(Sup, fun() -> Parent ! {done, 1} end),
    {ok, Pid2} = loom_job_sup:start_job(Sup, fun() -> Parent ! {done, 2} end),
    ?assertNotEqual(Pid1, Pid2),
    ?assertEqual([1, 2], lists:sort(collect(2))),
    unlink(Sup),
    exit(Sup, shutdown).

collect(0) -> [];
collect(N) ->
    receive {done, V} -> [V | collect(N - 1)] after 1000 -> error(missing_result) end.
