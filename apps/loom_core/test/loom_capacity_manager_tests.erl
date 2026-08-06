-module(loom_capacity_manager_tests).

-include_lib("eunit/include/eunit.hrl").
-include_lib("loom_store/include/loom_store.hrl").

grants_until_limit_then_queues_test() ->
    with_manager(#{max_workers => 1}, fun() ->
        {granted, Ref1} = request(<<"p1">>, <<"t1">>, normal),
        {queued, Ref2} = request(<<"p1">>, <<"t2">>, normal),
        #{active := Active, queued := 1} = loom_capacity_manager:status(),
        ?assert(maps:is_key(Ref1, Active)),
        ok = loom_capacity_manager:release(Ref1),
        ?assertEqual({capacity_granted, Ref2, <<"t2">>}, receive_grant()),
        #{active := Active2, queued := 0} = loom_capacity_manager:status(),
        ?assert(maps:is_key(Ref2, Active2))
    end).

round_robins_projects_and_honors_priority_test() ->
    with_manager(#{max_workers => 1}, fun() ->
        {granted, Running} = request(<<"running">>, <<"r1">>, normal),
        {queued, P1Low} = request(<<"p1">>, <<"p1-low">>, low),
        {queued, P1High} = request(<<"p1">>, <<"p1-high">>, high),
        {queued, P2Normal} = request(<<"p2">>, <<"p2-normal">>, normal),

        ok = loom_capacity_manager:release(Running),
        ?assertEqual({capacity_granted, P1High, <<"p1-high">>}, receive_grant()),
        ok = loom_capacity_manager:release(P1High),
        ?assertEqual({capacity_granted, P2Normal, <<"p2-normal">>}, receive_grant()),
        ok = loom_capacity_manager:release(P2Normal),
        ?assertEqual({capacity_granted, P1Low, <<"p1-low">>}, receive_grant())
    end).

cancel_removes_queued_request_test() ->
    with_manager(#{max_workers => 1}, fun() ->
        {granted, Running} = request(<<"p1">>, <<"t1">>, normal),
        {queued, Queued} = request(<<"p2">>, <<"t2">>, normal),
        ok = loom_capacity_manager:cancel(Queued),
        #{queued := 0} = loom_capacity_manager:status(),
        ok = loom_capacity_manager:release(Running),
        ?assertEqual(timeout, receive_grant())
    end).

cost_budget_denies_new_work_test() ->
    with_manager(#{max_workers => 1, project_budgets => #{<<"p1">> => 10}}, fun() ->
        ok = loom_capacity_manager:report_cost(<<"p1">>, 10),
        ?assertEqual(
            {denied, budget_exhausted},
            loom_capacity_manager:request(<<"p1">>, <<"t1">>, <<"user">>, normal, self())
        )
    end).

request(ProjectId, TaskId, Priority) ->
    loom_capacity_manager:request(ProjectId, TaskId, <<"user">>, Priority, self()).

receive_grant() ->
    receive
        Message = {capacity_granted, _, _} -> Message
    after 50 ->
        timeout
    end.

with_manager(Options, Test) ->
    application:set_env(loom_store, backend, loom_store_ets),
    ok = loom_store:init(),
    stop_existing_manager(),
    {ok, Pid} = loom_capacity_manager:start_link(Options),
    unlink(Pid),
    try Test()
    after
        gen_server:stop(Pid)
    end.

stop_existing_manager() ->
    case whereis(loom_capacity_manager) of
        undefined -> ok;
        Pid ->
            unlink(Pid),
            gen_server:stop(Pid)
    end.
