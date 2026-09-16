-module(loom_capacity_manager_tests).

-include_lib("eunit/include/eunit.hrl").
-include("loom_code_store.hrl").

grants_until_limit_then_queues_test() ->
    with_manager(#{max_workers => 1}, fun() ->
        {granted, Ref1} = request(<<"p1">>, <<"t1">>, normal),
        {queued, Ref2} = request(<<"p1">>, <<"t2">>, normal),
        #{active := Active, queued := 1} = loom_code_capacity_manager:status(),
        ?assert(maps:is_key(Ref1, Active)),
        ok = loom_code_capacity_manager:release(Ref1),
        ?assertEqual({capacity_granted, Ref2, <<"t2">>}, receive_grant()),
        #{active := Active2, queued := 0} = loom_code_capacity_manager:status(),
        ?assert(maps:is_key(Ref2, Active2))
    end).

round_robins_projects_and_honors_priority_test() ->
    with_manager(#{max_workers => 1}, fun() ->
        {granted, Running} = request(<<"running">>, <<"r1">>, normal),
        {queued, P1Low} = request(<<"p1">>, <<"p1-low">>, low),
        {queued, P1High} = request(<<"p1">>, <<"p1-high">>, high),
        {queued, P2Normal} = request(<<"p2">>, <<"p2-normal">>, normal),

        ok = loom_code_capacity_manager:release(Running),
        ?assertEqual({capacity_granted, P1High, <<"p1-high">>}, receive_grant()),
        ok = loom_code_capacity_manager:release(P1High),
        ?assertEqual({capacity_granted, P2Normal, <<"p2-normal">>}, receive_grant()),
        ok = loom_code_capacity_manager:release(P2Normal),
        ?assertEqual({capacity_granted, P1Low, <<"p1-low">>}, receive_grant())
    end).

cancel_removes_queued_request_test() ->
    with_manager(#{max_workers => 1}, fun() ->
        {granted, Running} = request(<<"p1">>, <<"t1">>, normal),
        {queued, Queued} = request(<<"p2">>, <<"t2">>, normal),
        ok = loom_code_capacity_manager:cancel(Queued),
        #{queued := 0} = loom_code_capacity_manager:status(),
        ok = loom_code_capacity_manager:release(Running),
        ?assertEqual(timeout, receive_grant())
    end).

cost_budget_denies_new_work_test() ->
    with_manager(#{max_workers => 1, project_budgets => #{<<"p1">> => 10}}, fun() ->
        ok = loom_code_capacity_manager:report_cost(<<"p1">>, 10),
        ?assertEqual(
            {denied, budget_exhausted},
            loom_code_capacity_manager:request(<<"p1">>, <<"t1">>, <<"user">>, normal, self())
        )
    end).

queued_owner_death_removes_request_before_capacity_available_test() ->
    with_manager(#{max_workers => 1}, fun() ->
        {granted, Busy} = request(<<"busy">>, <<"running">>, normal),
        Owner = spawn(fun() -> receive stop -> ok end end),
        {queued, Ref} = loom_code_capacity_manager:request(<<"assessment">>, undefined, <<"operator">>, normal, Owner),
        exit(Owner, kill),
        wait(fun() -> maps:get(queued, loom_code_capacity_manager:status()) =:= 0 end),
        ?assertEqual({error, not_found}, loom_code_capacity_manager:cancel(Ref)),
        ?assertEqual(1, map_size(maps:get(active, loom_code_capacity_manager:status()))),
        ok = loom_code_capacity_manager:release(Busy),
        ?assertEqual(0, map_size(maps:get(active, loom_code_capacity_manager:status())))
    end).

owner_death_clears_active_and_queued_leases_before_dispatch_test() ->
    with_manager(#{max_workers => 1}, fun() ->
        Owner = spawn(fun() -> receive stop -> ok end end),
        {granted, _} = loom_code_capacity_manager:request(<<"dead">>, <<"running">>, <<"operator">>, normal, Owner),
        {queued, _} = loom_code_capacity_manager:request(<<"dead">>, <<"queued">>, <<"operator">>, normal, Owner),
        {queued, Next} = request(<<"alive">>, <<"next">>, normal),
        exit(Owner, kill),
        ?assertEqual({capacity_granted, Next, <<"next">>}, receive_grant()),
        #{active := Active, queued := Queued} = loom_code_capacity_manager:status(),
        ?assertEqual([Next], maps:keys(Active)), ?assertEqual(0, Queued),
        %% The dead queued task must never have been admitted, even transiently.
        ?assertEqual([], [E || E <- loom_code_store:list_events(<<"dead">>),
            E#event.type =:= capacity_granted, E#event.task_id =:= <<"queued">>])
    end).

queued_monitor_cleanup_on_cancellation_and_budget_denial_test() ->
    with_manager(#{max_workers => 1, global_budget => 1}, fun() ->
        {granted, Busy} = request(<<"busy">>, <<"running">>, normal),
        {queued, Cancelled} = request(<<"cancelled">>, <<"queued">>, normal),
        ok = loom_code_capacity_manager:cancel(Cancelled),
        ?assertEqual(1, monitor_count()),
        {queued, Denied} = request(<<"denied">>, <<"queued">>, normal),
        ok = loom_code_capacity_manager:report_cost(<<"busy">>, 1),
        ok = loom_code_capacity_manager:release(Busy),
        receive {capacity_denied, Denied, <<"queued">>, budget_exhausted} -> ok
        after 1000 -> error(missing_budget_denial) end,
        ?assertEqual(0, monitor_count())
    end).

restart_reconstructs_reported_costs_test() ->
    application:set_env(loom_code_store, backend, loom_code_store_ets),
    ok = loom_code_store:init(),
    stop_existing_manager(),
    Options = #{max_workers => 1, project_budgets => #{<<"p1">> => 10}},
    {ok, Pid1} = loom_code_capacity_manager:start_link(Options),
    unlink(Pid1),
    ok = loom_code_capacity_manager:report_cost(<<"p1">>, 6),
    %% Simulates a full node restart against the same durable store: this
    %% service lives outside every project's supervision tree, so a
    %% same-node project restart never stops it -- only a full restart does.
    ok = gen_server:stop(Pid1),
    {ok, Pid2} = loom_code_capacity_manager:start_link(Options),
    unlink(Pid2),
    try
        ?assertEqual(6, maps:get(<<"p1">>, maps:get(costs, loom_code_capacity_manager:status()))),
        %% 6 (reconstructed) + 5 = 11 > the configured budget of 10: the
        %% restart must not have silently reset the spend to 0.
        ok = loom_code_capacity_manager:report_cost(<<"p1">>, 5),
        ?assertEqual(
            {denied, budget_exhausted},
            loom_code_capacity_manager:request(<<"p1">>, <<"t1">>, <<"user">>, normal, self())
        )
    after
        gen_server:stop(Pid2)
    end.

monitor_count() -> {monitors, Monitors} = process_info(whereis(loom_code_capacity_manager), monitors), length(Monitors).
wait(Fun) -> wait(Fun, 100).
wait(_, 0) -> error(wait_timeout);
wait(Fun, N) -> case Fun() of true -> ok; false -> timer:sleep(5), wait(Fun, N - 1) end.

request(ProjectId, TaskId, Priority) ->
    loom_code_capacity_manager:request(ProjectId, TaskId, <<"user">>, Priority, self()).

receive_grant() ->
    receive
        Message = {capacity_granted, _, _} -> Message
    after 50 ->
        timeout
    end.

with_manager(Options, Test) ->
    application:set_env(loom_code_store, backend, loom_code_store_ets),
    ok = loom_code_store:init(),
    stop_existing_manager(),
    {ok, Pid} = loom_code_capacity_manager:start_link(Options),
    unlink(Pid),
    try Test()
    after
        gen_server:stop(Pid)
    end.

stop_existing_manager() ->
    case whereis(loom_code_capacity_manager) of
        undefined -> ok;
        Pid ->
            unlink(Pid),
            gen_server:stop(Pid)
    end.
